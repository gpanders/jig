const std = @import("std");

const Allocator = std.mem.Allocator;

pub const read = @import("tools/read.zig");
pub const write = @import("tools/write.zig");
pub const edit = @import("tools/edit.zig");
pub const bash = @import("tools/bash.zig");
pub const schema = @import("tools/schema.zig");

/// Limits shared by the tools that return large amounts of text.
pub const max_output_lines = 2000;
pub const max_output_bytes = 50 * 1024;
pub const max_file_bytes = 64 * 1024 * 1024;

pub const Context = struct {
    io: std.Io,
    abort: *const std.atomic.Value(bool),
    /// Receives the detail of a failed call; the shared layer prefers it over the error name.
    detail: ?*?[]const u8 = null,
};

pub const Output = struct {
    text: []const u8,
    display: []const u8,
    is_error: bool = false,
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
            .parameters_json = schema.schemaJson(tool.Args),
        };
    }
    break :blk list;
};

pub fn run(ctx: Context, arena: Allocator, name: []const u8, args_json: []const u8) Output {
    inline for (tool_list) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return runTool(tool, ctx, arena, args_json);
    }
    return fail(arena, "unknown tool: {s}", .{name});
}

fn runTool(comptime tool: anytype, ctx: Context, arena: Allocator, args_json: []const u8) Output {
    var detail: ?[]const u8 = null;
    var inner = ctx;
    inner.detail = &detail;

    const args = std.json.parseFromSliceLeaky(tool.Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch |err| {
        return fail(arena, "invalid arguments for {s}: {s}", .{ tool.name, @errorName(err) });
    };

    return tool.run(inner, arena, args) catch |err| {
        if (detail) |text| return fail(arena, "{s}", .{text});
        return fail(arena, "{s}: {s}", .{ tool.name, message(err) });
    };
}

pub fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Output {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = true };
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
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to read.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"start\":{\"type\":\"integer\",\"description\":\"First line, 1-based and inclusive.\",\"minimum\":1},\"end\":{\"type\":\"integer\",\"description\":\"Last line, 1-based and inclusive.\",\"minimum\":1}},\"required\":[\"path\"]}},\"minItems\":1},\"required\":[\"files\"]}",
        definitions[0].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"content\":{\"type\":\"string\",\"description\":\"Full file content.\"}},\"required\":[\"path\",\"content\"]}",
        definitions[1].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to edit.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"changes\":{\"type\":\"array\",\"description\":\"Changes to apply, in any order.\",\"items\":{\"type\":\"object\",\"properties\":{\"pos\":{\"type\":\"integer\",\"description\":\"0-based byte offset in the file.\",\"minimum\":0},\"old\":{\"type\":\"string\",\"description\":\"Text expected at pos; empty inserts.\"},\"new\":{\"type\":\"string\",\"description\":\"Replacement text.\"}},\"required\":[\"pos\",\"old\",\"new\"]}},\"minItems\":1}},\"required\":[\"path\",\"changes\"]}},\"minItems\":1},\"required\":[\"files\"]}",
        definitions[2].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Command to run with bash.\"},\"timeout\":{\"type\":\"integer\",\"description\":\"Seconds before the process group is killed.\",\"minimum\":1,\"maximum\":1800},\"cwd\":{\"type\":\"string\",\"description\":\"Working directory for the command.\"}},\"required\":[\"command\",\"timeout\",\"cwd\"]}",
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

    const unknown = dir.callJson("nope", "{}");
    try testing.expect(unknown.is_error);
    try testing.expect(std.mem.indexOf(u8, unknown.text, "unknown tool") != null);

    try testing.expect(dir.callJson("read", "{").is_error);
    try testing.expect(dir.callJson("read", "{}").is_error);
    try testing.expect(dir.callJson("read", "{\"files\":\"x\"}").is_error);
    try testing.expect(dir.callJson("read", "{\"files\":[]}").is_error);
    try testing.expect(dir.callJson("write", "{\"path\":\"a.txt\"}").is_error);
    try testing.expect(dir.callJson("write", "{\"path\":5,\"content\":\"x\"}").is_error);
    try testing.expect(dir.callJson("bash", "{\"command\":\"true\",\"timeout\":10,\"cwd\":5}").is_error);
    try testing.expect(dir.callJson("bash", "{\"command\":\"true\",\"timeout\":1801,\"cwd\":\".\"}").is_error);
}

test "read, write and edit accept paths relative to the working directory" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    const relative = try dir.relative("rel.txt");

    const wrote = dir.call("write", .{ .path = relative, .content = "abc" });
    try testing.expect(!wrote.is_error);

    const read_back = dir.call("read", .{ .files = &.{.{ .path = relative }} });
    try testing.expect(!read_back.is_error);
    try testing.expect(std.mem.indexOf(u8, read_back.text, "1:0| abc") != null);

    const changes = &.{.{ .pos = @as(i64, 0), .old = "a", .new = "A" }};
    const edited = dir.call("edit", .{ .files = &.{.{ .path = relative, .changes = changes }} });
    try testing.expect(!edited.is_error);
    try testing.expectEqualStrings("Abc", try dir.read("rel.txt"));
}

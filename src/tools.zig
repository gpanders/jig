const std = @import("std");

const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const Abort = @import("abort.zig").Abort;

pub const read = @import("tools/read.zig");
pub const write = @import("tools/write.zig");
pub const edit = @import("tools/edit.zig");
pub const bash = @import("tools/bash.zig");
pub const schema = @import("tools/schema.zig");
pub const content = @import("tools/content.zig");

/// Limits shared by the tools that return large amounts of text.
pub const max_output_lines = 2000;
pub const max_output_bytes = 50 * 1024;
pub const max_file_bytes = 64 * 1024 * 1024;

pub const Context = struct {
    io: std.Io,
    abort: *const Abort,
    /// Receives the detail of a failed call; the shared layer prefers it over the error name.
    detail: ?*?[]const u8 = null,
};

/// One call's outcome. `text` is what the model sees. `details_json` is the
/// tool's own details for the UI and never goes to the model.
pub const Result = struct {
    text: []const u8,
    details_json: []const u8 = "",
    is_error: bool = false,
};

/// What a renderer returns.
pub const Render = union(enum) {
    /// Nothing to draw.
    none,
    /// Styled spans the view lays out on the call's state background.
    content: content.Content,
    /// A widget the tool draws itself, so the view only places it.
    widget: vxfw.Widget,
};

pub const CallContext = struct {
    arena: Allocator,
    /// The tool that was called.
    name: []const u8,
    /// The call's arguments, as JSON.
    args_json: []const u8,
};

pub const ResultContext = struct {
    arena: Allocator,
    /// The text the model sees.
    text: []const u8,
    /// The tool's details, as JSON. Empty when the tool has none.
    details_json: []const u8,
    /// True when the user expanded this call.
    expanded: bool,
};

/// Draws the call, or returns `.none` to leave it out.
pub const CallRenderer = *const fn (CallContext) Allocator.Error!Render;
/// Draws the result, or returns `.none` to leave it out.
pub const ResultRenderer = *const fn (ResultContext) Allocator.Error!Render;

pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

/// The tool modules. Order sets the schema order.
pub const modules = .{ read, write, edit, bash };

pub fn execute(ctx: Context, arena: Allocator, name: []const u8, args_json: []const u8) Result {
    inline for (modules) |module| {
        if (std.mem.eql(u8, module.definition.name, name)) return executeTool(module.definition, ctx, arena, args_json);
    }
    return fail(arena, "unknown tool: {s}", .{name});
}

fn executeTool(comptime tool: anytype, ctx: Context, arena: Allocator, args_json: []const u8) Result {
    var detail: ?[]const u8 = null;
    var inner = ctx;
    inner.detail = &detail;

    const args = std.json.parseFromSliceLeaky(tool.Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch |err| {
        return fail(arena, "invalid arguments for {s}: {s}", .{ tool.name, @errorName(err) });
    };

    const output = tool.execute(inner, arena, args) catch |err| {
        if (detail) |text| return fail(arena, "{s}", .{text});
        return fail(arena, "{s}: {s}", .{ tool.name, @errorName(err) });
    };

    return .{ .text = output.text, .details_json = detailsJson(arena, output) };
}

/// Serializes a tool's details for the UI. A tool without details gets none.
fn detailsJson(arena: Allocator, output: anytype) []const u8 {
    if (!@hasField(@TypeOf(output), "details")) return "";
    return std.json.Stringify.valueAlloc(arena, output.details, .{}) catch "";
}

pub fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .is_error = true };
}

/// Temporary directory used by the tool tests. Paths handed to the tools are
/// absolute, so the process working directory does not have to change.
pub const TestDir = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    abort: Abort = .{},

    const io = std.testing.io;

    pub fn init() !TestDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena_state.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);

        // The arena is filled after it is in place in this struct.
        var dir: TestDir = .{ .tmp = tmp, .arena_state = arena_state, .root = &.{} };
        dir.root = try dir.arena_state.allocator().dupe(u8, buffer[0..length]);
        return dir;
    }

    pub fn deinit(self: *TestDir) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    pub fn arena(self: *TestDir) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn path(self: *TestDir, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, sub });
    }

    /// Path relative to the process working directory.
    pub fn relative(self: *TestDir, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ ".zig-cache", "tmp", &self.tmp.sub_path, sub });
    }

    pub fn write(self: *TestDir, sub: []const u8, data: []const u8) ![]const u8 {
        if (std.fs.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
        return self.path(sub);
    }

    pub fn read(self: *TestDir, sub: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, sub, self.arena(), .limited(1 << 22));
    }

    pub fn call(self: *TestDir, name: []const u8, args: anytype) Result {
        const json = std.json.Stringify.valueAlloc(self.arena(), args, .{}) catch unreachable;
        return self.callJson(name, json);
    }

    pub fn callJson(self: *TestDir, name: []const u8, args_json: []const u8) Result {
        const ctx: Context = .{ .io = io, .abort = &self.abort };
        return execute(ctx, self.arena(), name, args_json);
    }
};

const testing = std.testing;

pub const definitions = blk: {
    var list: [modules.len]Definition = undefined;
    for (modules, 0..) |module, index| {
        list[index] = .{
            .name = module.definition.name,
            .description = module.definition.description,
            .parameters_json = schema.schemaJson(module.definition.Args),
        };
    }
    break :blk list;
};

test "the schema of each tool matches its expected JSON" {
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to read.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"start\":{\"type\":\"integer\",\"description\":\"First line, 1-based and inclusive.\",\"minimum\":1},\"end\":{\"type\":\"integer\",\"description\":\"Last line, 1-based and inclusive.\",\"minimum\":1}},\"required\":[\"path\"]},\"minItems\":1}},\"required\":[\"files\"]}",
        definitions[0].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"content\":{\"type\":\"string\",\"description\":\"Full file content.\"}},\"required\":[\"path\",\"content\"]}",
        definitions[1].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to edit.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"changes\":{\"type\":\"array\",\"description\":\"Changes to apply, in any order.\",\"items\":{\"type\":\"object\",\"properties\":{\"pos\":{\"type\":\"integer\",\"description\":\"0-based byte offset in the file.\",\"minimum\":0},\"old\":{\"type\":\"string\",\"description\":\"Text expected at pos; empty inserts.\"},\"new\":{\"type\":\"string\",\"description\":\"Replacement text.\"}},\"required\":[\"pos\",\"old\",\"new\"]},\"minItems\":1}},\"required\":[\"path\",\"changes\"]},\"minItems\":1}},\"required\":[\"files\"]}",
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
    var dir = try TestDir.init();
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
    var dir = try TestDir.init();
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

test "a tool without details reports none" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.path("a.txt");

    const wrote = dir.call("write", .{ .path = path, .content = "hi" });
    try testing.expectEqualStrings("", wrote.details_json);
    try testing.expect(std.mem.startsWith(u8, wrote.text, "wrote 2 bytes to "));

    const edited = dir.call("edit", .{ .files = &.{.{ .path = path, .changes = &.{.{ .pos = @as(u32, 0), .old = "hi", .new = "ho" }} }} });
    try testing.expectEqualStrings("", edited.details_json);
}

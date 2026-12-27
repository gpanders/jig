//! Bundled documentation discovery and the system prompt's docs section.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const below_prefix = "share/jig/doc";

/// Resolves the installed docs directory next to `program`, following symlinks.
/// Returns null if the docs directory or `index.md` does not exist.
pub fn dir(arena: Allocator, io: Io, program: []const u8) Allocator.Error!?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = if (Io.Dir.cwd().realPathFile(io, program, &buffer)) |len|
        buffer[0..len]
    else |_|
        program;
    const bin = Io.Dir.path.dirname(real) orelse return null;
    const path = try Io.Dir.path.resolveAlloc(arena, &.{ bin, "..", below_prefix });
    var docs = Io.Dir.cwd().openDir(io, path, .{}) catch return null;
    defer docs.close(io);
    docs.access(io, "index.md", .{}) catch return null;
    return path;
}

/// Builds the `docs` system prompt subsection pointing the model to `path`.
pub fn section(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        \\You run inside jig, a coding agent that the user can change with Lua.
        \\Its docs are in {s}: start with index.md. Read them when the user asks about jig,
        \\its settings or its extensions, or wants to change how jig works.
        \\To list, message, or control other jig sessions, use `jig session`. Read "Message another
        \\session" in cli.md first. Run `jig session --help` for the commands.
    , .{path});
}

const testing = std.testing;

const Prefix = struct {
    tmp: testing.TmpDir,
    root: []const u8,

    fn init(arena: Allocator, io: Io) !Prefix {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "bin");
        try tmp.dir.createDirPath(io, below_prefix ++ "/guide");
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/jig", .data = "" });
        try tmp.dir.writeFile(
            io,
            .{ .sub_path = below_prefix ++ "/index.md", .data = "# Docs\n\nSee the Sandbox page.\n" },
        );
        try tmp.dir.writeFile(
            io,
            .{ .sub_path = below_prefix ++ "/sandbox.md", .data = "# Sandbox\n\n  jig.sandbox = {}\nnothing here\n" },
        );
        try tmp.dir.writeFile(
            io,
            .{ .sub_path = below_prefix ++ "/guide/keys.md", .data = "Register an action with jig.action.\n" },
        );
        try tmp.dir.writeFile(io, .{ .sub_path = below_prefix ++ "/notes.txt", .data = "sandbox\n" });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return .{ .tmp = tmp, .root = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]) };
    }
};

test "docs resolve under executable prefix including symlinks or return null if missing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prefix: Prefix = try .init(arena, testing.io);
    defer prefix.tmp.cleanup();

    const expected = try Io.Dir.path.join(arena, &.{ prefix.root, below_prefix });
    try testing.expectEqualStrings(
        expected,
        (try dir(arena, testing.io, try Io.Dir.path.join(arena, &.{ prefix.root, "bin/jig" }))).?,
    );

    try prefix.tmp.dir.createDirPath(testing.io, "elsewhere/bin");
    try prefix.tmp.dir.symLink(testing.io, "../../bin/jig", "elsewhere/bin/jig", .{});
    try testing.expectEqualStrings(
        expected,
        (try dir(arena, testing.io, try Io.Dir.path.join(arena, &.{ prefix.root, "elsewhere/bin/jig" }))).?,
    );

    try prefix.tmp.dir.createDirPath(testing.io, "bare/bin");
    try prefix.tmp.dir.writeFile(testing.io, .{ .sub_path = "bare/bin/jig", .data = "" });
    try testing.expectEqual(
        null,
        try dir(arena, testing.io, try Io.Dir.path.join(arena, &.{ prefix.root, "bare/bin/jig" })),
    );
}

test "the section of the prompt names the docs directory, where to start, and the session commands" {
    const text = try section(testing.allocator, "/opt/jig/share/jig/doc");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "/opt/jig/share/jig/doc: start with index.md") != null);
    try testing.expect(std.mem.find(u8, text, "`jig session`") != null);
    try testing.expect(std.mem.find(u8, text, "cli.md") != null);
}

fn declared(arena: Allocator, types: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var table_prefix: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, types, '\n');
    while (lines.next()) |line| {
        if (table_prefix) |prefix| {
            if (std.mem.startsWith(u8, line, "}")) {
                table_prefix = null;
                continue;
            }
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.findScalar(u8, trimmed, '=')) |eq| {
                const field = std.mem.trim(u8, trimmed[0..eq], " \t");
                if (field.len > 0 and (std.ascii.isAlphabetic(field[0]) or field[0] == '_')) {
                    try names.append(arena, try arena.print("{s}.{s}", .{ prefix, field }));
                }
            }
            continue;
        }
        const start = if (std.mem.startsWith(u8, line, "function jig."))
            "function ".len
        else if (std.mem.startsWith(u8, line, "---@class jig."))
            "---@class ".len
        else if (std.mem.startsWith(u8, line, "jig.")) 0 else continue;
        const rest = line[start..];
        const end = std.mem.findAny(u8, rest, " (:") orelse rest.len;
        const name = rest[0..end];
        try names.append(arena, name);
        if (start == 0 and std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t\r"), "= {")) {
            table_prefix = name;
        }
    }
    return names.items;
}

test "every name of the Lua API in the docs is in its types" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "src/lua/jig.lua", "src/tui/options.lua" }) |path| {
        try names.appendSlice(
            arena,
            try declared(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))),
        );
    }
    try testing.expect(names.items.len > 20);
    const open = [_][]const u8{
        "jig.agents.",
        "jig.paths.",
        "jig.prompt.",
        "jig.tool.namespaces.",
        "jig.tools.",
    };
    const lua_sandbox = [_][]const u8{
        "jig.agent",
        "jig.catalog",
        "jig.catalog.describe",
        "jig.catalog.list",
        "jig.catalog.refresh",
        "jig.catalog.search",
        "jig.history",
        "jig.jobs",
        "jig.progress",
        "jig.post",
        "jig.usage",
    };

    var docs = try Io.Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer docs.close(io);
    var walker = try docs.walk(arena);
    defer walker.deinit();
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        const text = try docs.readFileAlloc(io, entry.path, arena, .limited(1 << 20));
        var index: usize = 0;
        while (std.mem.findPos(u8, text, index, "jig.")) |at| {
            var end = at + "jig.".len;
            while (end < text.len and (std.ascii.isAlphanumeric(
                text[end],
            ) or text[end] == '_' or text[end] == '.')) end += 1;
            index = end;
            const name = std.mem.trimEnd(u8, text[at..end], ".");
            if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or
                text[at - 1] == '/' or text[at - 1] == '.')) continue;
            if (std.mem.endsWith(
                u8,
                name,
                ".lua",
            ) or std.mem.endsWith(u8, name, ".md") or std.mem.eql(u8, name, "jig")) continue;
            const known = for (names.items) |declared_name| {
                if (std.mem.eql(u8, declared_name, name)) break true;
            } else for (open) |prefix| {
                if (std.mem.startsWith(u8, name, prefix)) break true;
            } else for (lua_sandbox) |sandbox_name| {
                if (std.mem.eql(u8, sandbox_name, name)) break true;
            } else false;
            if (!known) {
                std.debug.print("{s} names {s}, which the types do not have\n", .{ entry.path, name });
                return error.TestUnexpectedResult;
            }
            checked += 1;
        }
    }
    try testing.expect(checked > 20);
}

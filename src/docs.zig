//! The docs that ship with jig: where they are, what the system prompt says
//! about them, and `jig docs`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Where the docs are below the prefix, as `zig build` installs them.
const below_prefix = "share/jig/doc";

/// The absolute path of the docs of the jig program `program`, or null when
/// they are not there. Follows a link to the program, so a program that is
/// linked from another directory finds the docs it was installed with.
pub fn dir(io: Io, arena: Allocator, program: []const u8) Allocator.Error!?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = if (Io.Dir.cwd().realPathFile(io, program, &buffer)) |len| buffer[0..len] else |_| program;
    const bin = std.fs.path.dirname(real) orelse return null;
    const path = try std.fs.path.resolve(arena, &.{ bin, "..", below_prefix });
    var docs = Io.Dir.cwd().openDir(io, path, .{}) catch return null;
    defer docs.close(io);
    docs.access(io, "index.md", .{}) catch return null;
    return path;
}

/// The section of the system prompt that tells the model where the docs are.
pub fn section(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\You run inside jig, a coding agent that the user can change with Lua. Its docs are in {s}: start with index.md. Read them when the user asks about jig, its settings or its extensions, or wants to change how jig works. `jig docs <text>` prints the lines of the docs that hold the text.
    , .{path});
}

pub const Match = struct {
    /// The absolute path of the page.
    path: []const u8,
    /// From 1.
    line: usize,
    text: []const u8,
};

/// Each line of the Markdown pages below `root` that holds `query`, whatever
/// the case, page by page in the order of their paths, in `arena`.
pub fn search(io: Io, arena: Allocator, root: []const u8, query: []const u8) ![]const Match {
    var docs = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer docs.close(io);
    var pages: std.ArrayList([]const u8) = .empty;
    var walker = try docs.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        try pages.append(arena, try arena.dupe(u8, entry.path));
    }
    std.sort.heap([]const u8, pages.items, {}, lessThan);

    var matches: std.ArrayList(Match) = .empty;
    for (pages.items) |page| {
        const text = try docs.readFileAlloc(io, page, arena, .limited(16 * 1024 * 1024));
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            if (std.ascii.findIgnoreCase(line, query) == null) continue;
            try matches.append(arena, .{ .path = try std.fs.path.join(arena, &.{ root, page }), .line = number, .text = line });
        }
    }
    return matches.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// `jig docs [text...]`: prints where the docs are, or each line of them that
/// holds the text, as `path:line: text`. Returns the exit code: 1 when there
/// are no docs or no line holds the text.
pub fn command(io: Io, arena: Allocator, root: ?[]const u8, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const path = root orelse {
        try err.writeAll("jig: the docs are not installed next to this program\n");
        return 1;
    };
    if (args.len == 0) {
        try out.print("{s}\n", .{path});
        return 0;
    }
    const query = try std.mem.join(arena, " ", args);
    const matches = try search(io, arena, path, query);
    if (matches.len == 0) {
        try err.print("jig: no line of the docs holds \"{s}\"\n", .{query});
        return 1;
    }
    for (matches) |match| try out.print("{s}:{d}: {s}\n", .{ match.path, match.line, std.mem.trim(u8, match.text, " \t\r") });
    return 0;
}

const testing = std.testing;

/// A prefix with a program in `bin` and the docs where `zig build` puts them.
const Prefix = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(arena: Allocator) !Prefix {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "bin");
        try tmp.dir.createDirPath(testing.io, below_prefix ++ "/guide");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/jig", .data = "" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = below_prefix ++ "/index.md", .data = "# Docs\n\nSee the Sandbox page.\n" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = below_prefix ++ "/sandbox.md", .data = "# Sandbox\n\n  jig.sandbox = {}\nnothing here\n" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = below_prefix ++ "/guide/keys.md", .data = "Bind a key with jig.bind.\n" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = below_prefix ++ "/notes.txt", .data = "sandbox\n" });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return .{ .tmp = tmp, .root = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(testing.io, &buffer)]) };
    }
};

test "the docs are found below the prefix of the program, also through a link, and not when they are missing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prefix: Prefix = try .init(arena);
    defer prefix.tmp.cleanup();

    const expected = try std.fs.path.join(arena, &.{ prefix.root, below_prefix });
    try testing.expectEqualStrings(expected, (try dir(testing.io, arena, try std.fs.path.join(arena, &.{ prefix.root, "bin/jig" }))).?);

    try prefix.tmp.dir.createDirPath(testing.io, "elsewhere/bin");
    try prefix.tmp.dir.symLink(testing.io, "../../bin/jig", "elsewhere/bin/jig", .{});
    try testing.expectEqualStrings(expected, (try dir(testing.io, arena, try std.fs.path.join(arena, &.{ prefix.root, "elsewhere/bin/jig" }))).?);

    try prefix.tmp.dir.createDirPath(testing.io, "bare/bin");
    try prefix.tmp.dir.writeFile(testing.io, .{ .sub_path = "bare/bin/jig", .data = "" });
    try testing.expectEqual(null, try dir(testing.io, arena, try std.fs.path.join(arena, &.{ prefix.root, "bare/bin/jig" })));
}

test "jig docs prints the path, or the lines that hold the text in every page, whatever the case" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prefix: Prefix = try .init(arena);
    defer prefix.tmp.cleanup();
    const root = try std.fs.path.join(arena, &.{ prefix.root, below_prefix });

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    try testing.expectEqual(@as(u8, 0), try command(testing.io, arena, root, &.{}, &out.writer, &err.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{root}), out.written());

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), try command(testing.io, arena, root, &.{"JIG.SANDBOX"}, &out.writer, &err.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/sandbox.md:3: jig.sandbox = {{}}\n", .{root}), out.written());

    // The words are one text.
    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), try command(testing.io, arena, root, &.{ "the", "sandbox" }, &out.writer, &err.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/index.md:3: See the Sandbox page.\n", .{root}), out.written());

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), try command(testing.io, arena, root, &.{"sandbox"}, &out.writer, &err.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\{0s}/index.md:3: See the Sandbox page.
        \\{0s}/sandbox.md:1: # Sandbox
        \\{0s}/sandbox.md:3: jig.sandbox = {{}}
        \\
    , .{root}), out.written());

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), try command(testing.io, arena, root, &.{"jig.bind"}, &out.writer, &err.writer));
    try testing.expect(std.mem.endsWith(u8, out.written(), "/guide/keys.md:1: Bind a key with jig.bind.\n"));

    try testing.expectEqual(@as(u8, 1), try command(testing.io, arena, root, &.{"missing"}, &out.writer, &err.writer));
    try testing.expectEqualStrings("jig: no line of the docs holds \"missing\"\n", err.written());
    err.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 1), try command(testing.io, arena, null, &.{}, &out.writer, &err.writer));
    try testing.expectEqualStrings("jig: the docs are not installed next to this program\n", err.written());
}

test "the section of the prompt names the docs and how to search them" {
    const text = try section(testing.allocator, "/opt/jig/share/jig/doc");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "/opt/jig/share/jig/doc: start with index.md") != null);
    try testing.expect(std.mem.indexOf(u8, text, "`jig docs <text>`") != null);
}

/// The names of the Lua API that `types` declares: `jig.name = ` and
/// `function jig.name(`.
fn declared(arena: Allocator, types: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, types, '\n');
    while (lines.next()) |line| {
        const start = if (std.mem.startsWith(u8, line, "function jig."))
            "function ".len
        else if (std.mem.startsWith(u8, line, "---@class jig."))
            "---@class ".len
        else if (std.mem.startsWith(u8, line, "jig.")) 0 else continue;
        const rest = line[start..];
        const end = std.mem.indexOfAny(u8, rest, " (:") orelse rest.len;
        try names.append(arena, rest[0..end]);
    }
    return names.items;
}

test "every name of the Lua API in the docs is in its types" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "src/jig.lua", "src/tui/options.lua" }) |path| {
        try names.appendSlice(arena, try declared(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))));
    }
    try testing.expect(names.items.len > 20);
    // Their fields are known only when jig runs, or are the user's own.
    const open = [_][]const u8{ "jig.actions.", "jig.paths.", "jig.prompt.", "jig.tools." };

    var docs = try Io.Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer docs.close(io);
    var walker = try docs.walk(arena);
    defer walker.deinit();
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        const text = try docs.readFileAlloc(io, entry.path, arena, .limited(1 << 20));
        var index: usize = 0;
        while (std.mem.indexOfPos(u8, text, index, "jig.")) |at| {
            var end = at + "jig.".len;
            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '.')) end += 1;
            index = end;
            const name = std.mem.trimEnd(u8, text[at..end], ".");
            if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '/')) continue;
            if (std.mem.endsWith(u8, name, ".lua") or std.mem.endsWith(u8, name, ".md") or std.mem.eql(u8, name, "jig")) continue;
            const known = for (names.items) |declared_name| {
                if (std.mem.eql(u8, declared_name, name)) break true;
            } else for (open) |prefix| {
                if (std.mem.startsWith(u8, name, prefix)) break true;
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

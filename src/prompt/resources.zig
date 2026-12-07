//! Finds the resources that jig reads from directories, such as skills and
//! agents, and parses their YAML front matter.

const std = @import("std");
const config = @import("../providers/config.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The default directories for resources of `kind`, highest priority first:
/// `.agents/<kind>`, the data directory, the configuration directory and
/// `~/.agents/<kind>`.
pub fn places(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    config_dir: ?[]const u8,
    kind: []const u8,
) Allocator.Error![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(arena, try Io.Dir.path.join(arena, &.{ ".agents", kind }));
    const home = env.get("HOME");
    if (config.dataDir(arena, env)) |dir| {
        try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, kind }));
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => {},
    }
    if (config_dir) |dir| try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, kind }));
    if (home) |dir| try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, ".agents", kind }));
    return dirs.items;
}

/// Resolves `paths` to absolute paths (`~` from HOME, relative from `cwd`).
/// Drops `~` paths when HOME is unset.
pub fn expand(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    const home = env.get("HOME");
    for (paths) |path| {
        if (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/")) {
            if (home) |dir| try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, path[1..] }));
        } else if (Io.Dir.path.isAbsolute(path)) {
            try dirs.append(arena, path);
        } else {
            try dirs.append(arena, try Io.Dir.path.join(arena, &.{ cwd, path }));
        }
    }
    return dirs.items;
}

/// Reads `file` up to the end of its front matter, at most 256 KiB.
pub fn readFront(arena: Allocator, io: Io, file: Io.File, _: Io.File.Stat) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    while (text.items.len < 256 * 1024) {
        try text.ensureUnusedCapacity(arena, 4096);
        const room = text.unusedCapacitySlice();
        const length = file.readPositionalAll(io, room, text.items.len) catch return null;
        text.items.len += length;
        if (length < room.len or frontEnd(text.items, true) != null) break;
    }
    return try utf8(arena, text.items[0 .. frontEnd(text.items, false) orelse text.items.len]);
}

/// `bytes`, with each invalid UTF-8 sequence replaced.
pub fn utf8(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return arena.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

/// Returns whether `a` and `b` resolve to the same file.
pub fn samePlace(arena: Allocator, io: Io, a: []const u8, b: []const u8) Allocator.Error!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = try realPath(arena, io, a) orelse return false;
    const real_b = try realPath(arena, io, b) orelse return false;
    return std.mem.eql(u8, real_a, real_b);
}

fn realPath(arena: Allocator, io: Io, path: []const u8) Allocator.Error!?[]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// Parses optional string fields of `Front` from YAML front matter (plain,
/// quoted or `>`/`|` block scalars).
pub fn frontMatter(comptime Fields: type, text: []const u8) Fields {
    var front: Fields = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return front;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, " \r"), "---")) return front;
    var block: ?*?[]const u8 = null;
    var block_start: usize = 0;
    var block_end: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (std.mem.eql(u8, line, "---")) break;
        const start = @intFromPtr(raw.ptr) - @intFromPtr(text.ptr);
        if (block != null and (line.len == 0 or line[0] == ' ' or line[0] == '\t')) {
            if (block_start == 0) block_start = start;
            block_end = start + line.len;
            continue;
        }
        if (block) |slot| slot.* = if (block_start == 0) "" else text[block_start..block_end];
        block = null;
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..colon], " ");
        const slot = fieldOf(Fields, &front, key) orelse continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (value.len > 0 and (value[0] == '>' or value[0] == '|')) {
            block = slot;
            block_start = 0;
            continue;
        }
        slot.* = unquote(value);
    }
    if (block) |slot| slot.* = if (block_start == 0) "" else text[block_start..block_end];
    return front;
}

fn fieldOf(comptime Fields: type, front: *Fields, key: []const u8) ?*?[]const u8 {
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        if (std.mem.eql(u8, key, name)) return &@field(front, name);
    }
    return null;
}

/// Returns the Markdown body after YAML front matter, or all of `text` if none.
pub fn body(text: []const u8) []const u8 {
    return text[frontEnd(text, false) orelse text.len ..];
}

/// Returns the byte offset after front matter, 0 if absent, or null if unterminated.
/// When `require_newline` is true, ignores a trailing `---` without a newline
/// so chunked reads do not split `----` across buffers.
fn frontEnd(text: []const u8, require_newline: bool) ?usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return 0;
    if (require_newline and lines.index == null) return null;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, " \r"), "---")) return 0;
    while (lines.next()) |line| {
        if (require_newline and lines.index == null) return null;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \r"), "---")) {
            return lines.index orelse text.len;
        }
    }
    return null;
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
        return value[1 .. value.len - 1];
    }
    return value;
}

const testing = std.testing;

const Front = struct { name: ?[]const u8 = null, description: ?[]const u8 = null };

test "the front matter gives the name and the description, quoted, plain or as a block" {
    const plain = frontMatter(Front, "---\nname: pdf\ndescription: Read and write PDF files.\n---\n# PDF\n");
    try testing.expectEqualStrings("pdf", plain.name.?);
    try testing.expectEqualStrings("Read and write PDF files.", plain.description.?);

    const quoted = frontMatter(
        Front,
        "---\r\nname: \"zig\"\r\ndescription: 'Zig: build and test'\r\nlicense: MIT\r\n---\r\n",
    );
    try testing.expectEqualStrings("zig", quoted.name.?);
    try testing.expectEqualStrings("Zig: build and test", quoted.description.?);

    const folded = frontMatter(Front, "---\ndescription: >\n  Long text\n  on two lines.\nname: long\n---\n");
    try testing.expectEqualStrings("long", folded.name.?);
    try testing.expectEqualStrings("  Long text\n  on two lines.", folded.description.?);

    const none = frontMatter(Front, "# No front matter\n");
    try testing.expectEqual(null, none.name);

    const nested = frontMatter(
        Front,
        "---\nname: outer\nmetadata:\n  name: inner\n  description: nested\ndescription: top\n---\n",
    );
    try testing.expectEqualStrings("outer", nested.name.?);
    try testing.expectEqualStrings("top", nested.description.?);
}

test "default places follow priority while Lua paths resolve from home or cwd" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", "/home/me");

    const dirs = try places(arena, &env, "/home/me/.config/jig", "skills");
    const expected = [_][]const u8{
        ".agents/skills",
        "/home/me/.local/share/jig/skills",
        "/home/me/.config/jig/skills",
        "/home/me/.agents/skills",
    };
    try testing.expectEqual(expected.len, dirs.len);
    for (expected, dirs) |want, got| try testing.expectEqualStrings(want, got);
    try env.put("XDG_DATA_HOME", "/data");
    try testing.expectEqualStrings("/data/jig/skills", (try places(arena, &env, null, "skills"))[1]);

    const expanded = try expand(arena, &env, "/work", &.{ "~/team/skills", "/opt/skills", "local", "~" });
    const resolved = [_][]const u8{ "/home/me/team/skills", "/opt/skills", "/work/local", "/home/me" };
    for (resolved, expanded) |want, got| try testing.expectEqualStrings(want, got);
}

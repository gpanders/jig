//! Skill discovery (`SKILL.md` directories) and YAML front matter parsing.

const std = @import("std");
const config = @import("config.zig");
const FileCache = @import("FileCache.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
};

pub const Found = struct {
    skills: []const Skill,
    /// Discovery warnings (such as duplicate skill names), one line each.
    notices: []const []const u8,
};

/// Default skill search directories in priority order: project `.agents/skills`,
/// XDG data dir, config dir, and `~/.agents/skills`.
pub fn defaults(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    config_dir: ?[]const u8,
) Allocator.Error![]const []const u8 {
    return places(arena, env, config_dir, "skills");
}

/// Default search directories for `leaf` in the same priority order as `defaults`.
pub fn places(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    config_dir: ?[]const u8,
    leaf: []const u8,
) Allocator.Error![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(arena, try Io.Dir.path.join(arena, &.{ ".agents", leaf }));
    const home = env.get("HOME");
    if (config.dataDir(arena, env)) |dir| {
        try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, leaf }));
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => {},
    }
    if (config_dir) |dir| try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, leaf }));
    if (home) |dir| try dirs.append(arena, try Io.Dir.path.join(arena, &.{ dir, ".agents", leaf }));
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

/// Loads skills from `dirs` in priority order. Earlier directories shadow later
/// duplicates with a notice unless both resolve to the same file. `cache`
/// retains parsed front matter so files are re-read only when they change.
pub fn find(
    arena: Allocator,
    io: Io,
    cache: *FileCache,
    dirs: []const []const u8,
) Allocator.Error!Found {
    var skills: std.ArrayList(Skill) = .empty;
    var also: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    for (dirs) |dir_path| {
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
            try entries.append(arena, try arena.dupe(u8, entry.name));
        }
        std.sort.heap([]const u8, entries.items, {}, lessThan);
        for (entries.items) |entry| {
            const path = try Io.Dir.path.join(arena, &.{ dir_path, entry, "SKILL.md" });
            const file = try cache.get(arena, io, path, readFront) orelse continue;
            const front = frontMatter(Front, file.bytes);
            const skill: Skill = .{
                .name = try utf8(arena, front.name orelse entry),
                .description = front.description orelse "",
                .path = try utf8(arena, path),
            };
            const known = for (skills.items, 0..) |other, index| {
                if (std.mem.eql(u8, other.name, skill.name)) break index;
            } else null;
            if (known) |index| {
                if (!try samePlace(
                    arena,
                    io,
                    skills.items[index].path,
                    path,
                )) try also.items[index].append(arena, path);
            } else {
                try skills.append(arena, skill);
                try also.append(arena, .empty);
            }
        }
    }

    var notices: std.ArrayList([]const u8) = .empty;
    for (skills.items, also.items) |skill, others| {
        if (others.items.len == 0) continue;
        const list = try std.mem.join(arena, ", ", others.items);
        try notices.append(
            arena,
            try arena.print(
                "the skill {s} is in more than one place; using {s}, not {s}",
                .{ skill.name, skill.path, list },
            ),
        );
    }
    std.sort.heap(Skill, skills.items, {}, byName);
    return .{ .skills = skills.items, .notices = notices.items };
}

fn readFront(arena: Allocator, io: Io, file: Io.File, _: Io.File.Stat) Allocator.Error!?[]const u8 {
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

fn utf8(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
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

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn byName(_: void, a: Skill, b: Skill) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const Front = struct { name: ?[]const u8 = null, description: ?[]const u8 = null };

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

/// Renders `skills` into the `skills` system prompt subsection, or `""` if empty.
pub fn section(arena: Allocator, skills: []const Skill) Allocator.Error![]const u8 {
    if (skills.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "A skill tells how to do one kind of task. When a task matches the description of a skill, read its file " ++
            "first and follow it.\n",
    );
    for (skills) |skill| {
        var words = std.mem.tokenizeAny(u8, skill.description, " \n\t");
        try out.print(arena, "\n- {s} ({s}):", .{ skill.name, skill.path });
        while (words.next()) |word| try out.print(arena, " {s}", .{word});
    }
    return out.items;
}

const testing = std.testing;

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

test "skills sanitize invalid UTF-8 and do not split --- across chunk boundaries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    // Place "----" right across the 4096-byte readFront chunk boundary:
    // "---" at bytes 4093..4096 and "-" at byte 4096.
    var padded: std.ArrayList(u8) = .empty;
    try padded.appendSlice(arena, "---\nname: split\npad: ");
    const target_len = 4093;
    try padded.appendNTimes(arena, 'a', target_len - padded.items.len - 1);
    try padded.appendSlice(arena, "\n----\ndescription: kept\xffok\n---\nbody");
    try tmp.dir.createDirPath(io, "split");
    try tmp.dir.writeFile(io, .{ .sub_path = "split/SKILL.md", .data = padded.items });

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();
    const found = try find(arena, io, &cache, &.{root});
    try testing.expectEqual(1, found.skills.len);
    try testing.expectEqualStrings("split", found.skills[0].name);
    try testing.expectEqualStrings("kept\u{FFFD}ok", found.skills[0].description);
    try testing.expect(std.unicode.utf8ValidateSlice(found.skills[0].description));
}

test "higher-priority skill wins with notice for distinct files and sorts by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "project/zig/SKILL.md", "---\nname: zig\ndescription: The project's own.\n---\n" },
        .{ "global/zig/SKILL.md", "---\nname: zig\ndescription: The global one.\n---\n" },
        .{ "global/pdf/SKILL.md", "---\ndescription: PDF files.\n---\n" },
        .{ "global/empty/README.md", "not a skill" },
    };
    for (files) |file| {
        try tmp.dir.createDirPath(io, Io.Dir.path.dirname(file[0]).?);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const project = try Io.Dir.path.join(arena, &.{ root, "project" });
    const global = try Io.Dir.path.join(arena, &.{ root, "global" });

    const again = try Io.Dir.path.join(arena, &.{ root, "project", "..", "project" });
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();
    const missing = try Io.Dir.path.join(arena, &.{ root, "missing" });
    const found = try find(arena, io, &cache, &.{ project, missing, global, project, again });
    try testing.expectEqual(2, found.skills.len);
    try testing.expectEqualStrings("pdf", found.skills[0].name);
    try testing.expectEqualStrings("PDF files.", found.skills[0].description);
    try testing.expectEqualStrings("zig", found.skills[1].name);
    try testing.expectEqualStrings("The project's own.", found.skills[1].description);
    try testing.expectEqual(1, found.notices.len);
    try testing.expectEqualStrings(
        try arena.print(
            "the skill zig is in more than one place; using {s}/zig/SKILL.md, not {s}/zig/SKILL.md",
            .{ project, global },
        ),
        found.notices[0],
    );
}

test "a skill with a long body is listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const long = try arena.alloc(u8, 300 * 1024);
    @memset(long, 'x');
    try tmp.dir.createDirPath(io, "pdf");
    try tmp.dir.writeFile(io, .{
        .sub_path = "pdf/SKILL.md",
        .data = try std.mem.concat(arena, u8, &.{
            "---\nname: pdf\ndescription: PDF files.\n---\n",
            long,
        }),
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];

    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();
    const found = try find(arena, io, &cache, &.{root});
    try testing.expectEqual(1, found.skills.len);
    try testing.expectEqualStrings("PDF files.", found.skills[0].description);
}

test "default skill places follow priority while Lua paths resolve from home or cwd" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", "/home/me");

    const dirs = try defaults(arena, &env, "/home/me/.config/jig");
    const expected = [_][]const u8{
        ".agents/skills",
        "/home/me/.local/share/jig/skills",
        "/home/me/.config/jig/skills",
        "/home/me/.agents/skills",
    };
    try testing.expectEqual(expected.len, dirs.len);
    for (expected, dirs) |want, got| try testing.expectEqualStrings(want, got);
    try env.put("XDG_DATA_HOME", "/data");
    try testing.expectEqualStrings("/data/jig/skills", (try defaults(arena, &env, null))[1]);

    const expanded = try expand(arena, &env, "/work", &.{ "~/team/skills", "/opt/skills", "local", "~" });
    const resolved = [_][]const u8{ "/home/me/team/skills", "/opt/skills", "/work/local", "/home/me" };
    for (resolved, expanded) |want, got| try testing.expectEqualStrings(want, got);
}

test "the section lists each skill with its path and its description on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("", try section(arena, &.{}));
    const text = try section(
        arena,
        &.{.{ .name = "pdf", .description = "  Read PDF\n  files.", .path = "/s/pdf/SKILL.md" }},
    );
    try testing.expect(std.mem.endsWith(u8, text, "\n- pdf (/s/pdf/SKILL.md): Read PDF files."));
}

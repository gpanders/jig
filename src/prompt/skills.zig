//! Skill discovery (`SKILL.md` directories) and YAML front matter parsing.

const std = @import("std");
const FileCache = @import("FileCache.zig");
const resources = @import("resources.zig");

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
    return resources.places(arena, env, config_dir, "skills");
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
            const file = try cache.get(arena, io, path, resources.readFront) orelse continue;
            const front = resources.frontMatter(Front, file.bytes);
            const skill: Skill = .{
                .name = try resources.utf8(arena, front.name orelse entry),
                .description = front.description orelse "",
                .path = try resources.utf8(arena, path),
            };
            const known = for (skills.items, 0..) |other, index| {
                if (std.mem.eql(u8, other.name, skill.name)) break index;
            } else null;
            if (known) |index| {
                if (!try resources.samePlace(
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

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn byName(_: void, a: Skill, b: Skill) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const Front = struct { name: ?[]const u8 = null, description: ?[]const u8 = null };

/// Renders `skills` into the `skills` system prompt subsection, grouped into
/// project skills under `cwd` and global skills elsewhere, or `""` if empty.
pub fn section(arena: Allocator, skills: []const Skill, cwd: []const u8) Allocator.Error![]const u8 {
    if (skills.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "A skill tells how to do one kind of task. When a task matches the description of a skill, read its file " ++
            "first and follow it.",
    );
    try appendGroup(arena, &out, "project", skills, cwd, true);
    try appendGroup(arena, &out, "global", skills, cwd, false);
    return out.items;
}

fn appendGroup(
    arena: Allocator,
    out: *std.ArrayList(u8),
    heading: []const u8,
    skills: []const Skill,
    cwd: []const u8,
    in_project: bool,
) Allocator.Error!void {
    var wrote_heading = false;
    for (skills) |skill| {
        if (isUnder(skill.path, cwd) != in_project) continue;
        if (!wrote_heading) {
            try out.print(arena, "\n\n## {s}\n", .{heading});
            wrote_heading = true;
        }
        var words = std.mem.tokenizeAny(u8, skill.description, " \n\t");
        try out.print(arena, "\n- {s} ({s}):", .{ skill.name, skill.path });
        while (words.next()) |word| try out.print(arena, " {s}", .{word});
    }
}

fn isUnder(path: []const u8, cwd: []const u8) bool {
    const base = std.mem.trimEnd(u8, cwd, "/");
    if (base.len == 0) return false;
    if (!std.mem.startsWith(u8, path, base)) return false;
    return path.len > base.len and path[base.len] == '/';
}

const testing = std.testing;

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

test "the section segments project and global skills with paths and single-line descriptions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("", try section(arena, &.{}, "/work/app"));

    const global_only = try section(
        arena,
        &.{.{ .name = "pdf", .description = "  Read PDF\n  files.", .path = "/home/u/.agents/skills/pdf/SKILL.md" }},
        "/work/app",
    );
    try testing.expect(std.mem.find(u8, global_only, "## project") == null);
    try testing.expect(std.mem.endsWith(
        u8,
        global_only,
        "\n\n## global\n\n- pdf (/home/u/.agents/skills/pdf/SKILL.md): Read PDF files.",
    ));

    const mixed = try section(
        arena,
        &.{
            .{ .name = "local", .description = "Project skill.", .path = "/work/app/.agents/skills/local/SKILL.md" },
            .{ .name = "other", .description = "Sibling dir.", .path = "/work/app2/.agents/skills/other/SKILL.md" },
            .{ .name = "rex", .description = "Global skill.", .path = "/home/u/.agents/skills/rex/SKILL.md" },
        },
        "/work/app/",
    );
    try testing.expect(std.mem.endsWith(
        u8,
        mixed,
        "\n\n## project\n\n" ++
            "- local (/work/app/.agents/skills/local/SKILL.md): Project skill." ++
            "\n\n## global\n\n" ++
            "- other (/work/app2/.agents/skills/other/SKILL.md): Sibling dir.\n" ++
            "- rex (/home/u/.agents/skills/rex/SKILL.md): Global skill.",
    ));
}

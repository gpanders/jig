//! Context file discovery (`AGENTS.md`, etc.) from the config directory and
//! ancestor directories down to `cwd`.

const std = @import("std");
const content = @import("../protocol/content.zig");
const FileCache = @import("FileCache.zig");
const helpers = @import("../testing.zig");
const resources = @import("resources.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_names = [_][]const u8{"AGENTS.md"};

/// Per-file byte limit counted before invalid UTF-8 replacement.
pub const max_bytes = 256 * 1024;

pub const File = struct {
    path: []const u8,
    text: []const u8,
    /// True if the file exceeded `max_bytes` and `text` holds only its prefix.
    cut: bool = false,
};

/// Loads deduplicated context files from `config_dir` and each directory from
/// `/` down to `cwd`, in `names` order per directory. Replaces invalid UTF-8
/// with U+FFFD and reuses `cache` across requests.
pub fn find(
    arena: Allocator,
    io: Io,
    cache: *FileCache,
    config_dir: ?[]const u8,
    cwd: []const u8,
    names: []const []const u8,
) Allocator.Error![]const File {
    var files: std.ArrayList(File) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    if (config_dir) |dir| try dirs.append(arena, dir);
    if (cwd.len > 0) {
        const real = Io.Dir.cwd().realPathFileAlloc(io, cwd, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try arena.dupeSentinel(u8, cwd, 0),
        };
        if (real.len > 0 and real[0] == '/') {
            try dirs.append(arena, "/");
            var end: usize = 1;
            while (end < real.len) {
                end = std.mem.findScalarPos(u8, real, end, '/') orelse real.len;
                try dirs.append(arena, real[0..end]);
                end += 1;
            }
        }
    }

    var seen: std.ArrayList([]const u8) = .empty;
    for (dirs.items) |dir| for (names) |name| {
        const path = try Io.Dir.path.join(arena, &.{ dir, name });
        const entry = try cache.get(arena, io, path, read) orelse continue;
        const known = for (seen.items) |other| {
            if (std.mem.eql(u8, other, entry.real)) break true;
        } else false;
        if (known) continue;
        try seen.append(arena, entry.real);
        try files.append(arena, .{
            .path = try resources.utf8(arena, path),
            .text = entry.bytes,
            .cut = entry.stat.size > max_bytes,
        });
    };
    return files.items;
}

fn read(arena: Allocator, io: Io, file: Io.File, stat: Io.File.Stat) Allocator.Error!?[]const u8 {
    const buffer = try arena.alloc(u8, @min(stat.size, max_bytes + 1));
    var length = file.readPositionalAll(io, buffer, 0) catch return null;
    if (length > max_bytes) length = content.cut(buffer[0..length], max_bytes);
    return try resources.utf8(arena, buffer[0..length]);
}

/// Renders `files` into the `context` system prompt subsection, or `""` if empty.
pub fn section(arena: Allocator, files: []const File) Allocator.Error![]const u8 {
    if (files.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Notes from the user and the project, nearest last. Follow them.");
    for (files) |file| {
        try out.print(arena, "\n\n<file path=\"{s}\">\n{s}", .{ file.path, std.mem.trimEnd(u8, file.text, "\n") });
        if (file.cut) try out.print(arena, "\n[cut at {d} bytes]", .{max_bytes});
        try out.appendSlice(arena, "\n</file>");
    }
    return out.items;
}

const testing = std.testing;
const context = @This();

const Tree = struct {
    tmp: helpers.TempDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    cache: FileCache,

    fn init(self: *Tree, io: Io) !void {
        self.tmp = try helpers.TempDir.init(io);
        errdefer self.tmp.cleanup();
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.cache = .{ .gpa = testing.allocator };
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try self.arena_state.allocator().dupe(
            u8,
            buffer[0..try self.tmp.dir.realPath(io, &buffer)],
        );
    }

    fn deinit(self: *Tree) void {
        self.cache.deinit();
        self.tmp.cleanup();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn write(self: *Tree, sub: []const u8, text: []const u8) !void {
        if (Io.Dir.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(self.tmp.io, parent);
        try self.tmp.dir.writeFile(self.tmp.io, .{ .sub_path = sub, .data = text });
    }

    fn path(self: *Tree, sub: []const u8) ![]const u8 {
        return Io.Dir.path.join(self.arena_state.allocator(), &.{ self.root, sub });
    }

    fn find(self: *Tree, config: []const u8, cwd: []const u8, names: []const []const u8) ![]const File {
        const arena = self.arena_state.allocator();
        return context.find(arena, self.tmp.io, &self.cache, try self.path(config), try self.path(cwd), names);
    }
};

test "context files load from config dir then root to cwd in name order" {
    var tree: Tree = undefined;
    try tree.init(testing.io);
    defer tree.deinit();
    try tree.write("config/AGENTS.md", "global");
    try tree.write("a/AGENTS.md", "a");
    try tree.write("a/b/AGENTS.user.md", "b user");
    try tree.write("a/b/AGENTS.md", "b");
    try tree.write("a/b/c/other.md", "not a name");
    try tree.tmp.dir.createDirPath(testing.io, "a/b/c");

    const files = try tree.find("config", "a/b/c", &.{ "AGENTS.md", "AGENTS.user.md" });
    try testing.expectEqualStrings("global", files[0].text);
    try testing.expectEqualStrings(try tree.path("config/AGENTS.md"), files[0].path);
    // Ancestor directories above the temp dir (such as this repo) may contain AGENTS.md.
    const last = files[files.len - 3 ..];
    try testing.expectEqualStrings("a", last[0].text);
    try testing.expectEqualStrings("b", last[1].text);
    try testing.expectEqualStrings("b user", last[2].text);
    try testing.expectEqualStrings(try tree.path("a/b/AGENTS.user.md"), last[2].path);
}

test "context deduplicates files under config dir and truncates oversized files" {
    var tree: Tree = undefined;
    try tree.init(testing.io);
    defer tree.deinit();
    const arena = tree.arena_state.allocator();
    try tree.write("config/AGENTS.md", "global");
    const large = try arena.alloc(u8, max_bytes + 10);
    @memset(large, 'x');
    try tree.write("config/sub/AGENTS.md", large);

    const files = try tree.find("config", "config/sub", &.{"AGENTS.md"});
    var globals: usize = 0;
    for (files) |file| globals += @intFromBool(std.mem.eql(u8, file.text, "global"));
    try testing.expectEqual(1, globals);
    const cut = files[files.len - 1];
    try testing.expect(cut.cut);
    try testing.expectEqual(max_bytes, cut.text.len);
}

test "a context file is UTF-8 text, also when it holds other bytes or is cut inside a character" {
    var tree: Tree = undefined;
    try tree.init(testing.io);
    defer tree.deinit();
    const arena = tree.arena_state.allocator();
    try tree.write("config/AGENTS.md", "a\xffb");
    const large = try arena.alloc(u8, max_bytes + 10);
    @memset(large, 'x');
    @memcpy(large[max_bytes - 1 ..][0..3], "\u{20AC}");
    try tree.write("config/sub/AGENTS.md", large);

    const files = try tree.find("config", "config/sub", &.{"AGENTS.md"});
    try testing.expectEqualStrings("a\u{FFFD}b", files[0].text);
    const cut = files[files.len - 1];
    try testing.expect(cut.cut);
    try testing.expectEqual(max_bytes - 1, cut.text.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut.text));

    large[max_bytes - 1] = 'x';
    large[max_bytes] = 0x80;
    try tree.write("config/sub2/AGENTS.md", large);
    const stray = try tree.find("config", "config/sub2", &.{"AGENTS.md"});
    try testing.expectEqual(max_bytes, stray[stray.len - 1].text.len);
}

test "empty or nonexistent relative cwd skips ancestor root probe" {
    var tree: Tree = undefined;
    try tree.init(testing.io);
    defer tree.deinit();
    const arena = tree.arena_state.allocator();
    // If find() probes "/", it would read /etc/hosts via name "etc/hosts" on POSIX.
    const empty_cwd = try context.find(arena, testing.io, &tree.cache, null, "", &.{"etc/hosts"});
    try testing.expectEqual(0, empty_cwd.len);
    const missing_rel = try context.find(
        arena,
        testing.io,
        &tree.cache,
        null,
        "nonexistent-relative-dir",
        &.{"etc/hosts"},
    );
    try testing.expectEqual(0, missing_rel.len);
}

test "context section formats files under paths or stays empty without files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("", try section(arena, &.{}));
    const text = try section(
        arena,
        &.{
            .{ .path = "/c/AGENTS.md", .text = "# Rules\n\nBe kind.\n" },
            .{ .path = "/w/AGENTS.md", .text = "x", .cut = true },
        },
    );
    try testing.expectEqualStrings(
        \\Notes from the user and the project, nearest last. Follow them.
        \\
        \\<file path="/c/AGENTS.md">
        \\# Rules
        \\
        \\Be kind.
        \\</file>
        \\
        \\<file path="/w/AGENTS.md">
        \\x
        \\[cut at 262144 bytes]
        \\</file>
    , text);
}

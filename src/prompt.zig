//! The system prompt of each request, made of sections by name, so that it
//! says only what is true for the request.

const std = @import("std");
const context = @import("context.zig");
const FileCache = @import("FileCache.zig");
const skills = @import("skills.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The part that holds for every session. It names no tool, because a
/// session may not have every tool.
pub const base = @embedFile("prompt.md");

/// A part of the system prompt: its own lines, then its sections.
pub const Section = struct {
    name: []const u8,
    lines: []const []const u8 = &.{},
    sections: []const Section = &.{},
};

/// What the section `jig` of each request is made of, apart from its base
/// and its tools.
pub const Source = struct {
    io: Io,
    /// Empty leaves out the section `directory`.
    cwd: []const u8 = "",
    config_dir: ?[]const u8 = null,
    /// The names of the context files, which each request looks for again.
    context: []const []const u8 = &.{},
    context_cache: *FileCache,
    /// The places of skills, highest priority first, which each request
    /// looks in again.
    skills: []const []const u8 = &.{},
    skill_cache: *FileCache,
    /// The text of each section that does not change.
    agents: []const u8 = "",
    docs: []const u8 = "",
    sandbox: []const u8 = "",

    /// The sections of a request: `jig`, with `base_text` as its lines. Only
    /// a request `with_agents` has the section `agents`.
    pub fn sections(self: *const Source, arena: Allocator, base_text: []const u8, with_agents: bool) Allocator.Error![]const Section {
        var parts: std.ArrayList(Section) = .empty;
        if (with_agents) try add(arena, &parts, "agents", self.agents);
        const files = try context.find(
            self.io,
            arena,
            self.context_cache,
            self.config_dir,
            self.cwd,
            self.context,
        );
        try add(arena, &parts, "context", try context.section(arena, files));
        if (self.cwd.len > 0) {
            try add(arena, &parts, "directory", try std.fmt.allocPrint(arena, "Working directory: {s}", .{self.cwd}));
        }
        try add(arena, &parts, "docs", self.docs);
        try add(arena, &parts, "sandbox", self.sandbox);
        const found = try skills.find(self.io, arena, self.skill_cache, self.skills);
        try add(arena, &parts, "skills", try skills.section(arena, found.skills));
        return arena.dupe(Section, &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{base_text}), .sections = parts.items }});
    }

    fn add(arena: Allocator, parts: *std.ArrayList(Section), name: []const u8, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        try parts.append(arena, .{ .name = name, .lines = try arena.dupe([]const u8, &.{text}) });
    }
};

/// The guidelines of a tool, as a request has them.
pub const Guide = struct { name: []const u8, prompt: []const []const u8 };

/// `sections` with the section `tools` in `jig`: one section for each tool
/// in `list` that has guidelines, each guideline a bullet. It replaces a
/// section `tools` that `jig` had.
pub fn withTools(arena: Allocator, sections: []const Section, list: []const Guide) Allocator.Error![]const Section {
    var guides: std.ArrayList(Section) = .empty;
    for (list) |tool| {
        var lines: std.ArrayList([]const u8) = .empty;
        for (tool.prompt) |line| {
            const item = std.mem.trim(u8, line, " \n");
            if (item.len > 0) try lines.append(arena, try std.fmt.allocPrint(arena, "- {s}", .{item}));
        }
        if (lines.items.len > 0) try guides.append(arena, .{ .name = tool.name, .lines = lines.items });
    }
    const section: Section = .{ .name = "tools", .sections = guides.items };
    var out: std.ArrayList(Section) = try .initCapacity(arena, sections.len + 1);
    var found = false;
    for (sections) |top| {
        if (!std.mem.eql(u8, top.name, "jig")) {
            out.appendAssumeCapacity(top);
            continue;
        }
        found = true;
        var inner: std.ArrayList(Section) = try .initCapacity(arena, top.sections.len + 1);
        for (top.sections) |part| {
            if (!std.mem.eql(u8, part.name, "tools")) inner.appendAssumeCapacity(part);
        }
        inner.appendAssumeCapacity(section);
        out.appendAssumeCapacity(.{ .name = top.name, .lines = top.lines, .sections = inner.items });
    }
    if (!found) out.appendAssumeCapacity(.{ .name = "jig", .sections = try arena.dupe(Section, &.{section}) });
    return out.items;
}

/// The system prompt of `sections`: `jig` first, then the others by name.
/// Each section is a tag with its name, which holds its lines, then its
/// sections by name, each a Markdown heading one level below the last. A
/// section without text is left out.
pub fn render(arena: Allocator, sections: []const Section) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try sorted(arena, sections, true)) |section| try write(arena, &out, section, 0);
    return out.items;
}

fn sorted(arena: Allocator, sections: []const Section, jig_first: bool) Allocator.Error![]const Section {
    const copy = try arena.dupe(Section, sections);
    std.sort.insertion(Section, copy, jig_first, before);
    return copy;
}

fn before(jig_first: bool, a: Section, b: Section) bool {
    if (jig_first and !std.mem.eql(u8, a.name, b.name)) {
        if (std.mem.eql(u8, a.name, "jig")) return true;
        if (std.mem.eql(u8, b.name, "jig")) return false;
    }
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Adds `section` to `out`, a blank line after what is there: a tag at
/// `depth` 0, and a heading of that level below it.
fn write(arena: Allocator, out: *std.ArrayList(u8), section: Section, depth: usize) Allocator.Error!void {
    var body: std.ArrayList(u8) = .empty;
    const text = std.mem.trim(u8, try std.mem.join(arena, "\n", section.lines), "\n");
    if (std.mem.trim(u8, text, " \t\n").len > 0) try body.appendSlice(arena, text);
    for (try sorted(arena, section.sections, false)) |inner| try write(arena, &body, inner, depth + 1);
    if (body.items.len == 0) return;
    if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
    if (depth > 0) {
        try out.appendNTimes(arena, '#', @min(depth, 6));
        try out.print(arena, " {s}\n\n{s}", .{ section.name, body.items });
        return;
    }
    try out.appendSlice(arena, "<section name=\"");
    for (section.name) |byte| switch (byte) {
        '"' => try out.appendSlice(arena, "&quot;"),
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        else => try out.append(arena, byte),
    };
    try out.print(arena, "\">\n{s}\n</section>", .{body.items});
}

const testing = std.testing;

test "jig comes first, then the other sections by name, each a tag with its lines and then its sections by name as headings, and a section without text is left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try render(arena, &.{
        .{ .name = "memory", .lines = &.{ "Remember.", "" }, .sections = &.{
            .{ .name = "project", .lines = &.{"- p"} },
            .{ .name = "global", .lines = &.{"- g\n"}, .sections = &.{.{ .name = "old", .lines = &.{"- o"} }} },
            .{ .name = "empty", .lines = &.{ "", " " } },
        } },
        .{ .name = "jig", .lines = &.{"You help.\n"}, .sections = &.{.{ .name = "a\"<b&" }} },
        .{ .name = "blank" },
        .{ .name = "alpha", .lines = &.{ "one", "", "  two" } },
    });
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\You help.
        \\</section>
        \\
        \\<section name="alpha">
        \\one
        \\
        \\  two
        \\</section>
        \\
        \\<section name="memory">
        \\Remember.
        \\
        \\# global
        \\
        \\- g
        \\
        \\## old
        \\
        \\- o
        \\
        \\# project
        \\
        \\- p
        \\</section>
    , text);
    try testing.expectEqualStrings("<section name=\"a&quot;&lt;b&amp;\">\nx\n</section>", try render(arena, &.{.{ .name = "a\"<b&", .lines = &.{"x"} }}));
    // Markdown has six levels of headings, so deeper sections stay at the sixth.
    var deep: Section = .{ .name = "8", .lines = &.{"deep"} };
    var level: u8 = 7;
    while (level > 0) : (level -= 1) {
        const inner = try arena.dupe(Section, &.{deep});
        deep = .{ .name = try std.fmt.allocPrint(arena, "{d}", .{level}), .sections = inner };
    }
    try testing.expect(std.mem.endsWith(u8, try render(arena, &.{deep}), "\n###### 7\n\n###### 8\n\ndeep\n</section>"));
}

test "the section tools of jig has the guidelines of each tool that has them, one bullet each, in place of one that was there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guides = [_]Guide{
        .{ .name = "second", .prompt = &.{ "one", "", "two\n" } },
        .{ .name = "quiet", .prompt = &.{} },
        .{ .name = "first", .prompt = &.{"Use it first."} },
    };
    const jig: Section = .{ .name = "jig", .lines = &.{"You help."}, .sections = &.{.{ .name = "tools", .lines = &.{"old"} }} };
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\You help.
        \\
        \\# tools
        \\
        \\## first
        \\
        \\- Use it first.
        \\
        \\## second
        \\
        \\- one
        \\- two
        \\</section>
    , try render(arena, try withTools(arena, &.{jig}, &guides)));
    // Without jig, a hook removed it, and jig holds only the tools.
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\# tools
        \\
        \\## first
        \\
        \\- Use it first.
        \\</section>
    , try render(arena, try withTools(arena, &.{}, guides[1..])));
}

test "the section jig has the base, the agents only when asked, the context files and the skills as they are at each request, the docs, the sandbox and the directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(testing.io, &buffer)]);
    const skill_dir = try std.fs.path.join(arena, &.{ root, "skills" });
    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();

    const source: Source = .{
        .io = testing.io,
        .cwd = root,
        // No directory above the test has a file of this name.
        .context = &.{"jig-test-notes.md"},
        .context_cache = &context_cache,
        .skills = &.{skill_dir},
        .skill_cache = &skill_cache,
        .agents = "The agents.",
        .docs = "The docs.",
        .sandbox = "A sandbox.",
    };
    const without = try render(arena, try source.sections(arena, "You help.", false));
    try testing.expect(std.mem.startsWith(u8, without, "<section name=\"jig\">\nYou help.\n\n# directory\n\nWorking directory: "));
    for ([_][]const u8{ "agents", "context", "skills" }) |name| {
        try testing.expect(std.mem.indexOf(u8, without, try std.fmt.allocPrint(arena, "\n# {s}\n", .{name})) == null);
    }
    try testing.expect(std.mem.indexOf(u8, without, "# docs\n\nThe docs.\n\n# sandbox\n\nA sandbox.\n</section>") != null);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-test-notes.md", .data = "Rules of the project.\n" });
    try tmp.dir.createDirPath(testing.io, "skills/pdf");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "skills/pdf/SKILL.md", .data = "---\nname: pdf\ndescription: PDF files.\n---\n" });
    const with = try render(arena, try source.sections(arena, "You help.", true));
    const order = [_][]const u8{ "\n# agents\n\nThe agents.", "\n# context\n", "Rules of the project.", "\n# directory\n", "\n# docs\n", "\n# sandbox\n", "\n# skills\n", "- pdf (" };
    var at: usize = 0;
    for (order) |part| {
        errdefer std.debug.print("missing or out of order: {s}\n{s}\n", .{ part, with });
        at = std.mem.indexOfPos(u8, with, at, part).?;
    }
}

test "the built-in tools have their guidelines, one bullet each" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var guides: [tools.builtin.len]Guide = undefined;
    for (&guides, tools.builtin) |*guide, tool| guide.* = .{ .name = tool.name, .prompt = tool.prompt };
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\# tools
        \\
        \\## bash
        \\
        \\- Use bash for commands. Commands run in cwd (default: session working directory).
        \\- Bash commands are killed when their timeout expires (default: 120 seconds).
        \\- Filter bash command output with tools like grep, head, tail, or sed to only keep relevant output in context.
        \\- Run long bash commands with `background=true`, and check on them with job. An event arrives when a job ends.
        \\- Commands get the session id, the model and the thinking level in `JIG_SESSION_ID`, `JIG_MODEL` and `JIG_THINKING`.
        \\
        \\## edit
        \\
        \\- Read the file first, and copy old from what you read, without the line numbers.
        \\- Give old enough lines that it occurs once.
        \\- Put all the changes to one file in one call.
        \\
        \\## job
        \\
        \\- Use job to read what a background command wrote since the last time, or to stop it.
        \\
        \\## read
        \\
        \\- Read a file before you change it, so that you know what is there.
        \\- Read several files with several calls in one reply.
        \\- For a large file, read the lines you need with offset and limit.
        \\- Read a screenshot or another image to see it.
        \\
        \\## write
        \\
        \\- Use write for a new file, or to replace all of a file. It replaces what is there.
        \\- Parent directories are made for you.
        \\</section>
    , try render(arena, try withTools(arena, &.{}, &guides)));
}

test "the base names no tool, and each built-in tool has guidelines" {
    var words = std.mem.tokenizeAny(u8, base, " \n\t.,;:!?()`'\"-*_/");
    while (words.next()) |word| {
        for (tools.builtin) |tool| {
            errdefer std.debug.print("the base names {s}\n", .{tool.name});
            try testing.expect(!std.ascii.eqlIgnoreCase(word, tool.name));
        }
    }
    for (tools.builtin) |tool| {
        errdefer std.debug.print("{s} has no guidelines\n", .{tool.name});
        try testing.expect(tool.prompt.len > 0);
    }
}

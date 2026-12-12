//! Per-request system prompt assembly from named sections.

const std = @import("std");
const context = @import("context.zig");
const FileCache = @import("FileCache.zig");
const skills = @import("skills.zig");
const content = @import("../protocol/content.zig");
const provider = @import("../providers/provider.zig");
const tools = @import("../tools/tools.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Base prompt shared by all sessions. Omits tool names because available tools vary per session.
pub const base = @embedFile("prompt.md");

pub const Section = struct {
    name: []const u8,
    lines: []const []const u8 = &.{},
    sections: []const Section = &.{},
};

/// Inputs for the `jig` system prompt section besides the base prompt and tools.
pub const Source = struct {
    io: Io,
    /// Empty omits the `directory` section.
    cwd: []const u8 = "",
    config_dir: ?[]const u8 = null,
    /// Context filenames re-checked on every request.
    context: []const []const u8 = &.{},
    context_cache: *FileCache,
    /// Skill directories in priority order, re-checked on every request.
    skills: []const []const u8 = &.{},
    skill_cache: *FileCache,
    agents: []const u8 = "",
    docs: []const u8 = "",
    sandbox: []const u8 = "",

    /// Builds the `jig` section with `base_text` and dynamic subsections.
    pub const Include = struct {
        agents: bool = true,
        skills: bool = true,
    };

    /// Builds the `jig` section in `arena`, omitting optional subsections when
    /// disabled or empty.
    pub fn sections(
        self: *const Source,
        arena: Allocator,
        base_text: []const u8,
        include: Include,
    ) Allocator.Error![]const Section {
        var parts: std.ArrayList(Section) = .empty;
        if (include.agents) try add(arena, &parts, "agents", self.agents);
        const files = try context.find(
            arena,
            self.io,
            self.context_cache,
            self.config_dir,
            self.cwd,
            self.context,
        );
        try add(arena, &parts, "context", try context.section(arena, files));
        if (self.cwd.len > 0) {
            try add(arena, &parts, "directory", try arena.print("Working directory: {s}", .{self.cwd}));
        }
        try add(arena, &parts, "docs", self.docs);
        try add(arena, &parts, "sandbox", self.sandbox);
        if (include.skills) {
            const found = try skills.find(arena, self.io, self.skill_cache, self.skills);
            try add(arena, &parts, "skills", try skills.section(arena, found.skills, self.cwd));
        }
        return arena.dupe(
            Section,
            &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{base_text}), .sections = parts.items }},
        );
    }

    fn add(arena: Allocator, parts: *std.ArrayList(Section), name: []const u8, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        try parts.append(arena, .{ .name = name, .lines = try arena.dupe([]const u8, &.{text}) });
    }
};

/// Maximum bytes included in the system prompt for one tool namespace's instructions.
pub const max_namespace_bytes: usize = 4096;

const background_intro_base: []const []const u8 = &.{
    "Tools with a `background` argument accept `background=true` to run as a background job and return a job number " ++
        "at once.",
    "",
    "- Use `background=true` for slow calls (builds, test suites, servers, large queries) when you have independent " ++
        "work to do, want to run several slow calls at once, or expect a command to exceed its timeout.",
    "- Skip `background=true` for quick calls or when the next step needs the result immediately.",
};
const background_intro_with_job: []const []const u8 = background_intro_base ++ .{
    "- Do other work while jobs run, or end your reply to wait. An event arrives when a job finishes. Do not poll " ++
        "`job__status` in a loop.",
};
const background_intro_without_job: []const []const u8 = background_intro_base ++ .{
    "- Do other work while jobs run, or end your reply to wait. An event arrives when a job finishes.",
};

pub fn withTools(
    arena: Allocator,
    sections: []const Section,
    offered: provider.ToolSet,
) Allocator.Error![]const Section {
    var guides: std.ArrayList(Section) = .empty;
    var guide_names: std.array_hash_map.String(void) = .empty;
    var namespaces: std.array_hash_map.String([]const u8) = .empty;
    var has_background = false;
    for (offered.keys(), offered.values()) |name, tool| {
        if (tool.background and std.mem.find(u8, tool.parameters_json, "\"background\"") != null) {
            has_background = true;
        }
        var lines: std.ArrayList([]const u8) = .empty;
        for (tool.prompt) |line| {
            const item = std.mem.trim(u8, line, " \n");
            if (item.len > 0) try lines.append(arena, try arena.print("- {s}", .{item}));
        }
        if (lines.items.len > 0) {
            try guides.append(arena, .{ .name = name, .lines = lines.items });
            try guide_names.put(arena, name, {});
        }
        if (tool.namespace_description) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                if (std.mem.find(u8, name, "__")) |sep| {
                    if (sep > 0) {
                        const ns = name[0..sep];
                        if (!namespaces.contains(ns)) try namespaces.put(arena, ns, trimmed);
                    }
                }
            }
        }
    }
    for (namespaces.keys(), namespaces.values()) |ns, text| {
        if (guide_names.contains(ns)) continue;
        const body = try truncateNamespaceText(arena, text);
        try guides.append(arena, .{ .name = ns, .lines = try arena.dupe([]const u8, &.{body}) });
    }
    const intro: []const []const u8 = if (!has_background)
        &.{}
    else if (offered.contains("job__status"))
        background_intro_with_job
    else
        background_intro_without_job;
    const section: Section = .{ .name = "tools", .lines = intro, .sections = guides.items };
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

fn truncateNamespaceText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len <= max_namespace_bytes) return text;
    var cut = content.cut(text, max_namespace_bytes);
    const min_line_cut = cut -| 256;
    if (std.mem.findScalarLast(u8, text[min_line_cut..cut], '\n')) |rel| {
        if (min_line_cut + rel > 0) cut = min_line_cut + rel;
    }
    const kept = std.mem.trimEnd(u8, text[0..cut], " \t\r\n");
    return arena.print("{s}\n...[truncated]", .{kept});
}

/// Renders `sections` into a system prompt: `jig` first, then the rest sorted
/// by name. Built-in `jig` subsections render from most static to most dynamic
/// (`docs`, `agents`, `skills`, `sandbox`, `tools`, `context`, `directory`),
/// followed by custom subsections sorted by name. Top-level sections render as
/// `<section>` tags and nested sections as Markdown headings. Empty sections
/// are omitted.
pub fn render(arena: Allocator, sections: []const Section) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, estimateList(sections, 0));
    const ordered = try sorted(arena, sections, .top_level);
    var wrote = false;
    for (ordered) |section| {
        if (try write(arena, &out, section, 0, wrote)) wrote = true;
    }
    return out.items;
}

const SortOrder = enum { top_level, jig_subsections, alphabetical };

const jig_subsection_order = [_][]const u8{
    "docs",
    "agents",
    "skills",
    "sandbox",
    "tools",
    "context",
    "directory",
};

fn jigRank(name: []const u8) usize {
    for (jig_subsection_order, 0..) |known, index| {
        if (std.mem.eql(u8, name, known)) return index;
    }
    return jig_subsection_order.len;
}

fn sorted(arena: Allocator, sections: []const Section, order: SortOrder) Allocator.Error![]const Section {
    if (sections.len <= 1) return sections;
    const copy = try arena.dupe(Section, sections);
    std.sort.insertion(Section, copy, order, before);
    return copy;
}

fn before(order: SortOrder, a: Section, b: Section) bool {
    switch (order) {
        .top_level => {
            if (!std.mem.eql(u8, a.name, b.name)) {
                if (std.mem.eql(u8, a.name, "jig")) return true;
                if (std.mem.eql(u8, b.name, "jig")) return false;
            }
        },
        .jig_subsections => {
            const ra = jigRank(a.name);
            const rb = jigRank(b.name);
            if (ra != rb) return ra < rb;
        },
        .alphabetical => {},
    }
    return std.mem.lessThan(u8, a.name, b.name);
}

const depth_max = 16;

const LineSpan = struct {
    first: usize,
    first_off: usize,
    last: usize,
    last_end: usize,
};

fn trimLines(lines: []const []const u8) ?LineSpan {
    var has_visible = false;
    for (lines) |line| {
        if (std.mem.findNone(u8, line, " \t\n") != null) {
            has_visible = true;
            break;
        }
    }
    if (!has_visible) return null;

    var first: usize = 0;
    var first_off: usize = 0;
    while (first < lines.len) : (first += 1) {
        if (std.mem.findNone(u8, lines[first], "\n")) |off| {
            first_off = off;
            break;
        }
    }
    var last: usize = lines.len;
    var last_end: usize = 0;
    while (last > first) {
        last -= 1;
        const trimmed_end = std.mem.trimEnd(u8, lines[last], "\n").len;
        if (trimmed_end > 0) {
            last_end = trimmed_end;
            break;
        }
    }
    return .{ .first = first, .first_off = first_off, .last = last, .last_end = last_end };
}

fn hasContent(section: Section, depth: usize) bool {
    if (trimLines(section.lines) != null) return true;
    if (depth >= depth_max) return false;
    for (section.sections) |inner| {
        if (hasContent(inner, depth + 1)) return true;
    }
    return false;
}

fn estimateList(sections: []const Section, depth: usize) usize {
    var total: usize = 0;
    for (sections) |section| total += estimateSection(section, depth);
    return total;
}

fn estimateSection(section: Section, depth: usize) usize {
    var total: usize = 32 + section.name.len;
    for (section.lines) |line| total += line.len + 1;
    if (depth < depth_max) total += estimateList(section.sections, depth + 1);
    return total;
}

fn appendLines(
    arena: Allocator,
    out: *std.ArrayList(u8),
    lines: []const []const u8,
    span: LineSpan,
) Allocator.Error!void {
    if (span.first == span.last) {
        try out.appendSlice(arena, lines[span.first][span.first_off..span.last_end]);
        return;
    }
    try out.appendSlice(arena, lines[span.first][span.first_off..]);
    for (lines[span.first + 1 .. span.last]) |line| {
        try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    try out.append(arena, '\n');
    try out.appendSlice(arena, lines[span.last][0..span.last_end]);
}

/// Appends `section` to `out` separated by a blank line: XML tag at `depth` 0
/// or a Markdown heading at deeper levels. Returns whether anything was written.
fn write(
    arena: Allocator,
    out: *std.ArrayList(u8),
    section: Section,
    depth: usize,
    need_sep: bool,
) Allocator.Error!bool {
    std.debug.assert(depth <= depth_max);
    const span = trimLines(section.lines);
    if (span == null and !hasContent(section, depth)) return false;

    if (need_sep) try out.appendSlice(arena, "\n\n");
    if (depth > 0) {
        try out.appendNTimes(arena, '#', @min(depth, 6));
        try out.append(arena, ' ');
        try out.appendSlice(arena, section.name);
        try out.appendSlice(arena, "\n\n");
    } else {
        try out.appendSlice(arena, "<section name=\"");
        for (section.name) |byte| switch (byte) {
            '"' => try out.appendSlice(arena, "&quot;"),
            '&' => try out.appendSlice(arena, "&amp;"),
            '<' => try out.appendSlice(arena, "&lt;"),
            else => try out.append(arena, byte),
        };
        try out.appendSlice(arena, "\">\n");
    }

    var child_sep = false;
    if (span) |lines_span| {
        try appendLines(arena, out, section.lines, lines_span);
        child_sep = true;
    }
    if (depth < depth_max) {
        const child_order: SortOrder = if (depth == 0 and std.mem.eql(u8, section.name, "jig"))
            .jig_subsections
        else
            .alphabetical;
        for (try sorted(arena, section.sections, child_order)) |inner| {
            if (try write(arena, out, inner, depth + 1, child_sep)) child_sep = true;
        }
    }
    if (depth == 0) try out.appendSlice(arena, "\n</section>");
    return true;
}

const testing = std.testing;

test "render orders jig first, sorts sections and subsections as headings, drops empty" {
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
    try testing.expectEqualStrings(
        "<section name=\"a&quot;&lt;b&amp;\">\nx\n</section>",
        try render(arena, &.{.{ .name = "a\"<b&", .lines = &.{"x"} }}),
    );
    // Markdown caps headings at level 6.
    var deep: Section = .{ .name = "8", .lines = &.{"deep"} };
    var level: u8 = 7;
    while (level > 0) : (level -= 1) {
        const inner = try arena.dupe(Section, &.{deep});
        deep = .{ .name = try arena.print("{d}", .{level}), .sections = inner };
    }
    try testing.expectStringEndsWith(try render(arena, &.{deep}), "\n###### 7\n\n###### 8\n\ndeep\n</section>");
}

test "tools section renders bulleted tool guidelines replacing any previous tools section" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var offered: provider.ToolSet = .empty;
    try offered.put(
        arena,
        "second",
        .{ .description = "", .parameters_json = "{}", .prompt = &.{ "one", "", "two\n" } },
    );
    try offered.put(arena, "quiet", .{ .description = "", .parameters_json = "{}" });
    try offered.put(arena, "first", .{ .description = "", .parameters_json = "{}", .prompt = &.{"Use it first."} });
    const jig: Section = .{
        .name = "jig",
        .lines = &.{"You help."},
        .sections = &.{.{ .name = "tools", .lines = &.{"old"} }},
    };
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
    , try render(arena, try withTools(arena, &.{jig}, offered)));
    var only_first: provider.ToolSet = .empty;
    try only_first.put(arena, "quiet", .{ .description = "", .parameters_json = "{}" });
    try only_first.put(arena, "first", .{ .description = "", .parameters_json = "{}", .prompt = &.{"Use it first."} });
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\# tools
        \\
        \\## first
        \\
        \\- Use it first.
        \\</section>
    , try render(arena, try withTools(arena, &.{}, only_first)));

    var namespaced: provider.ToolSet = .empty;
    try namespaced.put(arena, "docs__search", .{
        .description = "Search docs.",
        .parameters_json = "{}",
        .visibility = .lua,
        .namespace_description = "First paragraph.\n\nSecond paragraph with rules.",
    });
    try namespaced.put(arena, "docs__get", .{
        .description = "Get doc.",
        .parameters_json = "{}",
        .visibility = .lua,
        .namespace_description = "First paragraph.\n\nSecond paragraph with rules.",
    });
    try namespaced.put(arena, "quiet__ping", .{
        .description = "Ping.",
        .parameters_json = "{}",
        .visibility = .lua,
    });
    const big = try arena.alloc(u8, max_namespace_bytes + 500);
    @memset(big, 'x');
    try namespaced.put(arena, "huge__op", .{
        .description = "Big op.",
        .parameters_json = "{}",
        .visibility = .lua,
        .namespace_description = big,
    });
    const rendered = try render(arena, try withTools(arena, &.{}, namespaced));
    try testing.expect(std.mem.find(
        u8,
        rendered,
        "## docs\n\nFirst paragraph.\n\nSecond paragraph with rules.",
    ) != null);
    // Emitted once even though two docs__* tools were offered.
    try testing.expectEqual(
        std.mem.find(u8, rendered, "## docs").?,
        std.mem.findLast(u8, rendered, "## docs").?,
    );
    try testing.expect(std.mem.find(u8, rendered, "## quiet") == null);
    try testing.expect(std.mem.find(u8, rendered, "## huge\n\n") != null);
    try testing.expect(std.mem.find(u8, rendered, "...[truncated]") != null);
    try testing.expect(rendered.len < max_namespace_bytes + 512);
}

test "jig section assembles base, optional agents, context, skills, docs, sandbox and cwd" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(testing.io, &buffer)]);
    const skill_dir = try Io.Dir.path.join(arena, &.{ root, "skills" });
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
    const without = try render(arena, try source.sections(arena, "You help.", .{ .agents = false, .skills = false }));
    try testing.expectStringStartsWith(
        without,
        "<section name=\"jig\">\nYou help.\n\n# docs\n\nThe docs.\n\n" ++
            "# sandbox\n\nA sandbox.\n\n# directory\n\nWorking directory: ",
    );
    for ([_][]const u8{ "agents", "context", "skills" }) |name| {
        try testing.expect(std.mem.find(u8, without, try arena.print("\n# {s}\n", .{name})) == null);
    }

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-test-notes.md", .data = "Rules of the project.\n" });
    try tmp.dir.createDirPath(testing.io, "skills/pdf");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "skills/pdf/SKILL.md", .data = "---\nname: pdf\ndescription: PDF files.\n---\n" },
    );
    const offered = try tools.definitionsOf(arena, &tools.builtin);
    const with = try render(arena, try withTools(arena, try source.sections(arena, "You help.", .{}), offered));
    const order = [_][]const u8{
        "\n# docs\n",
        "\n# agents\n\nThe agents.",
        "\n# skills\n",
        "## project\n\n- pdf: PDF files.",
        "\n# sandbox\n",
        "\n# tools\n",
        "\n# context\n",
        "Rules of the project.",
        "\n# directory\n",
    };
    var at: usize = 0;
    for (order) |part| {
        errdefer std.debug.print("missing or out of order: {s}\n{s}\n", .{ part, with });
        at = std.mem.findPos(u8, with, at, part).?;
    }
}

test "the built-in tools have their guidelines and namespace descriptions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const offered = try tools.definitionsOf(arena, &tools.builtin);
    try testing.expectEqualStrings("<section name=\"jig\">\n# tools\n\n" ++
        "Tools with a `background` argument accept `background=true` to run as a background job and return a " ++
        "job number at once.\n\n" ++
        "- Use `background=true` for slow calls (builds, test suites, servers, large queries) when you have " ++
        "independent work to do, want to run several slow calls at once, or expect a command to exceed its " ++
        "timeout.\n" ++
        "- Skip `background=true` for quick calls or when the next step needs the result immediately.\n" ++
        "- Do other work while jobs run, or end your reply to wait. An event arrives when a job finishes. " ++
        "Do not poll `job__status` in a loop.\n\n" ++
        "## bash\n\n" ++
        "- Use bash for commands. Commands run in cwd (default: session working directory).\n" ++
        "- Bash commands are killed when their timeout expires (default: 120 seconds). Background commands " ++
        "have no timeout.\n" ++
        "- Filter bash command output with tools like grep, head, tail, or sed to only keep relevant output " ++
        "in context.\n" ++
        "- Commands get the session id, the model and the thinking level in `JIG_SESSION_ID`, `JIG_MODEL` and " ++
        "`JIG_THINKING`.\n" ++
        \\
        \\## cd
        \\
        \\- Use cd to work in another directory, such as another workspace of the project, for more than one call.
        \\
        \\## display
        \\
    ++
        "\n- Use display to show charts, diagrams, HTML visualizations, documents, code walkthroughs, or images.\n" ++
        "- Omit surface for inline transcript display. Pass surface (e.g. \"walkthrough\") for a persistent " ++
        "side view.\n" ++
        "- Pass path for files on disk (with optional start_line, end_line, and annotations) or content with " ++
        "mime.\n" ++
        "- For interactive surfaces with live JSON data, allowlisted actions, or removal, use jig.ui.surfaces in " ++
        "lua.\n" ++
        "- Displayed content is visible only to the user; use read when you need to inspect a file or image " ++
        "yourself.\n\n" ++
        \\## edit
        \\
        \\- Read the file first, and copy old from what you read, without the line numbers.
        \\- Give old enough lines that it occurs once.
        \\- Put all the changes to one file in one call.
        \\
        \\## job
        \\
    ++
        "\nBackground jobs that this agent started. A tool call with background=true runs as a job and returns " ++
        "its number. An event arrives when a job ends.\n\n" ++
        "## lua\n\n" ++
        "- Use `lua` to combine or filter tool calls, run concurrent batches with `jig.parallel`, or run " ++
        "multi-step workflows in one call.\n" ++
        "- Use `background = true` with `timeout = 0` for long-running workflows and polling loops without " ++
        "extra turns or context bloat.\n" ++
        "- Use `jig.time.sleep(seconds)` for interruptible waits and polling backoff instead of shell sleeps. " ++
        "It does not count toward the tool call limit.\n" ++
        "- Persist structured JSON checkpoints and reusable Lua helper source strings across calls with " ++
        "`jig.store`. Load stored helpers with text-only `load(jig.store.get(key), \"=\" .. key, \"t\")()`.\n" ++
        "- Use `jig.models.text(req)` (including inside `jig.parallel`) for stateless classification, " ++
        "summarization, or extraction without growing conversation context.\n" ++
        "- Keep intermediate tool output in Lua variables, stay within the tool and model call budgets, and " ++
        "print concise progress or a final summary (`print` streams live while running).\n" ++
        \\
        \\## read
        \\
        \\- Read a file before you change it, so that you know what is there.
        \\- Read several files with several calls in one reply.
        \\- For a large file, read the lines you need with offset and limit.
        \\- Read a screenshot or another image to see it.
        \\
        \\## skill
        \\
        \\- Load a skill with the skill tool when a task matches its description in the skills section.
        \\
        \\## write
        \\
        \\- Use write for a new file, or to replace all of a file. It replaces what is there.
        \\- Parent directories are made for you.
        \\</section>
    , try render(arena, try withTools(arena, &.{}, offered)));
}

test "withTools gates background guidance on offered tools and job availability" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var no_bg: provider.ToolSet = .empty;
    try no_bg.put(arena, "ping", .{ .description = "", .parameters_json = "{}", .prompt = &.{"Ping."} });
    const rendered_none = try render(arena, try withTools(arena, &.{}, no_bg));
    try testing.expect(std.mem.find(u8, rendered_none, "background=true") == null);

    var hidden_bg: provider.ToolSet = .empty;
    try hidden_bg.put(arena, "spawn", .{
        .description = "",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"prompt\":{\"type\":\"string\"}}}",
        .lua_parameters_json = "{\"type\":\"object\",\"properties\":{\"prompt\":{\"type\":\"string\"}," ++
            "\"background\":{\"type\":\"boolean\",\"default\":true,\"visibility\":\"lua\"}}}",
        .prompt = &.{"Spawn."},
        .background = true,
    });
    const rendered_hidden = try render(arena, try withTools(arena, &.{}, hidden_bg));
    try testing.expect(std.mem.find(u8, rendered_hidden, "background=true") == null);

    var bg_no_job: provider.ToolSet = .empty;
    try bg_no_job.put(arena, "slow", .{
        .description = "",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"background\":{\"type\":\"boolean\"}}}",
        .prompt = &.{"Slow."},
        .background = true,
    });
    const rendered_no_job = try render(arena, try withTools(arena, &.{}, bg_no_job));
    try testing.expect(std.mem.find(u8, rendered_no_job, "background=true") != null);
    try testing.expect(std.mem.find(u8, rendered_no_job, "Do not poll `job__status` in a loop.") == null);

    try bg_no_job.put(arena, "job__status", .{ .description = "", .parameters_json = "{}" });
    const rendered_with_job = try render(arena, try withTools(arena, &.{}, bg_no_job));
    try testing.expect(std.mem.find(u8, rendered_with_job, "Do not poll `job__status` in a loop.") != null);
}

test "base prompt names no tools while every built-in tool defines guidelines or a namespace description" {
    var words = std.mem.tokenizeAny(u8, base, " \n\t.,;:!?()`'\"-*_/");
    while (words.next()) |word| {
        for (tools.builtin) |tool| {
            errdefer std.debug.print("the base names {s}\n", .{tool.name});
            try testing.expect(!std.ascii.eqlIgnoreCase(word, tool.name));
        }
    }
    for (tools.builtin) |tool| {
        errdefer std.debug.print("{s} has no guidelines\n", .{tool.name});
        try testing.expect(tool.prompt.len > 0 or tool.namespace_description != null);
    }
}

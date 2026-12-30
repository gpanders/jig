//! Agent definitions: the agents that sessions run, from Markdown files,
//! `jig.agents` and the built-in `default` agent.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const protocol = @import("../protocol/protocol.zig");
const resources = @import("resources.zig");

/// `jig.limits`.
pub const Limits = struct {
    /// How many levels of agents the root agent can have below it. Null means unlimited.
    depth: ?u32 = 2,
    /// Maximum active (non-quiescent) child agents in the session tree. Null means unlimited.
    agents: ?u32 = 64,
    /// Maximum running background jobs across the session. Null means unlimited.
    jobs: ?u32 = 64,
    /// Seconds after which an idle session stops. Null means that it does not stop.
    idle: ?u32 = null,

    /// The default of `idle` for a session with a journal.
    pub const saved_idle = 4 * std.time.s_per_hour;

    /// A problem with the values, or null.
    pub fn check(self: Limits) ?[]const u8 {
        if (self.idle) |idle| if (idle == 0) return "idle must be at least 1";
        return null;
    }
};

/// Limits on one period of an agent's work, from when it becomes busy until it
/// is quiescent. Null means unlimited.
pub const WorkLimits = struct {
    /// Model requests with their replies and tool calls. A retried request
    /// counts once.
    steps: ?u32 = null,
    /// Seconds.
    time: ?f64 = null,
    /// USD, with the agents below. Models without a price do not count.
    cost: ?f64 = null,

    pub const Kind = enum { steps, time, cost };

    /// A problem with the values, or null.
    pub fn check(self: WorkLimits) ?[]const u8 {
        if (self.steps) |steps| if (steps == 0) return "steps must be at least 1";
        if (self.time) |time| if (!(time > 0)) return "time must be more than 0";
        if (self.cost) |cost| if (!(cost > 0)) return "cost must be more than 0";
        return null;
    }

    /// These limits with each field that `over` sets.
    pub fn with(self: WorkLimits, over: WorkLimits) WorkLimits {
        return .{
            .steps = over.steps orelse self.steps,
            .time = over.time orelse self.time,
            .cost = over.cost orelse self.cost,
        };
    }
};

/// How a period of an agent's work ended.
pub const WorkEnd = union(enum) {
    completed,
    failed,
    stopped,
    /// The agent was stopped because it reached this limit.
    limit: WorkLimits.Kind,
};

/// Agent definition: system prompt, allowed tools and model selection.
pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    /// The tools it can use, or null for the session tools apart from
    /// `without`. Before `inherit`, it can hold `+name` and `-name` entries,
    /// and null takes the tools of the parent.
    tools: ?[]const []const u8 = null,
    /// The tools it cannot use when `tools` is null.
    without: []const []const u8 = &.{},
    /// Null for the model of the parent, or of the session at the root.
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    /// Agents below it do not inherit them.
    limits: WorkLimits = .{},
    /// System prompt in place of Jig's base prompt. Empty takes the prompt of
    /// the parent, or the base prompt at the root.
    prompt: []const u8 = "",
    /// Its file. Empty for the built-in one.
    path: []const u8 = "",

    /// A copy whose memory is all in `arena`.
    pub fn dupe(self: Definition, arena: Allocator) Allocator.Error!Definition {
        var out: Definition = undefined;
        inline for (comptime std.meta.tags(std.meta.FieldEnum(Definition))) |tag| {
            const name = @tagName(tag);
            @field(out, name) = switch (tag) {
                .name, .description, .prompt, .path => try arena.dupe(u8, @field(self, name)),
                .tools => if (self.tools) |names| try dupeAll(arena, names) else null,
                .without => try dupeAll(arena, self.without),
                .model => if (self.model) |m| try arena.dupe(u8, m) else null,
                .thinking => self.thinking,
                .limits => self.limits,
            };
        }
        return out;
    }

    fn dupeAll(arena: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
        const copy = try arena.alloc([]const u8, names.len);
        for (names, copy) |name, *slot| slot.* = try arena.dupe(u8, name);
        return copy;
    }

    pub fn mayUse(self: *const Definition, name: []const u8) bool {
        if (self.tools) |names| return contains(names, name);
        return !contains(self.without, name);
    }
};
/// The built-in agent, which has the base prompt and every tool. The root
/// session runs it.
pub const default: Definition = .{
    .name = "default",
    .description = "Researches a question or does a task of several steps, with the tools of the session.",
};
/// The places of agents when `init.lua` does not change them, highest
/// priority first: the project's `.agents/agents`, then the data directory,
/// the config directory and `~/.agents/agents`.
pub fn defaults(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    config_dir: ?[]const u8,
) Allocator.Error![]const []const u8 {
    return resources.places(arena, env, config_dir, "agents");
}

pub const Found = struct {
    /// Sorted by name, one for each name, `default` among them.
    definitions: []const Definition,
    /// `default` as the root session runs it.
    root: Definition = default,
    /// Discovery warnings, one line each.
    notices: []const []const u8,
};

/// Loads agent definitions from Markdown files in `dirs` (priority order)
/// plus the built-in `default` agent. Earlier duplicates shadow later ones with
/// a notice unless both resolve to the same file. A file can override `default`.
pub fn find(arena: Allocator, io: Io, dirs: []const []const u8) Allocator.Error!Found {
    var definitions: std.ArrayList(Definition) = .empty;
    var notices: std.ArrayList([]const u8) = .empty;
    for (dirs) |dir_path| {
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
        std.sort.heap([]const u8, names.items, {}, lessThan);
        for (names.items) |file_name| {
            const path = try Io.Dir.path.join(arena, &.{ dir_path, file_name });
            const bytes = Io.Dir.cwd().readFileAlloc(
                io,
                path,
                arena,
                .limited(file_bytes_max + 1),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => {
                    try notices.append(arena, try arena.print(
                        "cannot read the agent file {s}: it is larger than {d} KiB",
                        .{ path, file_bytes_max / 1024 },
                    ));
                    continue;
                },
                else => {
                    try notices.append(arena, try arena.print("cannot read the agent file {s}: {t}", .{ path, err }));
                    continue;
                },
            };
            const text = try resources.utf8(arena, bytes);
            var definition = try parse(arena, text, file_name[0 .. file_name.len - ".md".len], path, &notices);
            if (definition.description.len == 0 and std.mem.eql(u8, definition.name, default.name)) {
                definition.description = default.description;
            }
            const known = for (definitions.items) |other| {
                if (std.mem.eql(u8, other.name, definition.name)) break other;
            } else null;
            if (known) |other| {
                if (try resources.samePlace(arena, io, other.path, path)) continue;
                try notices.append(
                    arena,
                    try arena.print(
                        "the agent {s} is in more than one place; using {s}, not {s}",
                        .{ other.name, other.path, path },
                    ),
                );
                continue;
            }
            try definitions.append(arena, definition);
        }
    }
    const has_default = for (definitions.items) |definition| {
        if (std.mem.eql(u8, definition.name, default.name)) break true;
    } else false;
    if (!has_default) try definitions.append(arena, default);
    std.sort.heap(Definition, definitions.items, {}, byName);
    return .{ .definitions = definitions.items, .notices = notices.items };
}

/// An agent as `jig.agents` sets it. A null field keeps the value from the
/// agent's file or from the built-in agent.
pub const Settings = struct {
    description: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    limits: ?WorkLimits = null,
    prompt: ?[]const u8 = null,
};

pub const Named = struct { name: []const u8, settings: Settings };

const file_bytes_max = 256 * 1024;

/// The agents of `found` with the fields that `set` names, sorted by name.
/// A name in `set` that `found` lacks adds an agent. An agent other than
/// `default` with no description is left out with a notice.
pub fn resolve(arena: Allocator, found: Found, set: []const Named) Allocator.Error!Found {
    var definitions: std.ArrayList(Definition) = .empty;
    try definitions.appendSlice(arena, found.definitions);
    var notices: std.ArrayList([]const u8) = .empty;
    try notices.appendSlice(arena, found.notices);
    for (set) |named| {
        const settings = named.settings;
        const known = for (definitions.items) |*definition| {
            if (std.mem.eql(u8, definition.name, named.name)) break definition;
        } else null;
        const definition = known orelse added: {
            try definitions.append(arena, .{ .name = named.name, .description = "" });
            break :added &definitions.items[definitions.items.len - 1];
        };
        if (settings.description) |text| definition.description = text;
        if (settings.tools) |names| definition.tools = try layerTools(arena, definition.tools, names);
        if (settings.model) |id| definition.model = id;
        if (settings.thinking) |level| definition.thinking = level;
        if (settings.limits) |given| definition.limits = definition.limits.with(given);
        if (settings.prompt) |text| definition.prompt = text;
    }
    var kept: usize = 0;
    for (definitions.items) |definition| {
        if (definition.description.len == 0 and !std.mem.eql(u8, definition.name, default.name)) {
            try notices.append(arena, if (definition.path.len > 0)
                try arena.print(
                    "the agent {s} in {s} has no description; it is left out",
                    .{ definition.name, definition.path },
                )
            else
                try arena.print("jig.agents.{s} has no description; it is left out", .{definition.name}));
            continue;
        }
        definitions.items[kept] = definition;
        kept += 1;
    }
    definitions.shrinkRetainingCapacity(kept);
    const base = for (definitions.items) |definition| {
        if (std.mem.eql(u8, definition.name, default.name)) break definition;
    } else added: {
        try definitions.append(arena, default);
        break :added default;
    };
    std.sort.heap(Definition, definitions.items, {}, byName);
    return .{
        .definitions = definitions.items,
        .root = try inherit(arena, base, .{ .name = "", .description = "" }),
        .notices = notices.items,
    };
}

/// `definition` as an agent below `parent` runs it. Each optional field
/// that `definition` leaves unset takes the value from `parent`. A tools
/// list of only `+name` and `-name` entries changes the tools of `parent`.
pub fn inherit(arena: Allocator, definition: Definition, parent: Definition) Allocator.Error!Definition {
    var out = definition;
    if (definition.tools) |entries| try editTools(arena, &out, entries, parent) else {
        out.tools = parent.tools;
        out.without = parent.without;
    }
    if (out.model == null) out.model = parent.model;
    if (out.thinking == null) out.thinking = parent.thinking;
    if (out.prompt.len == 0) out.prompt = parent.prompt;
    return out;
}

const Front = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    tools: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
};

/// The agent of one file. `stem` names it when the file does not.
fn parse(
    arena: Allocator,
    text: []const u8,
    stem: []const u8,
    path: []const u8,
    notices: *std.ArrayList([]const u8),
) Allocator.Error!Definition {
    const front = resources.frontMatter(Front, text);
    var definition: Definition = .{
        .name = front.name orelse stem,
        .description = front.description orelse "",
        .model = front.model,
        .prompt = std.mem.trim(u8, resources.body(text), " \r\n"),
        .path = path,
    };
    if (front.tools) |list| definition.tools = try toolList(arena, list);
    if (front.thinking) |level| {
        definition.thinking = std.meta.stringToEnum(protocol.Level, level) orelse thinking: {
            try notices.append(
                arena,
                try arena.print(
                    "the agent {s} has the thinking level {s}, which is not known; it is left unset",
                    .{ definition.name, level },
                ),
            );
            break :thinking null;
        };
    }
    return definition;
}

/// The names of a list such as `read, bash` or `[read, "bash"]`.
fn toolList(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    const inner = std.mem.trim(u8, text, " []");
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, inner, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \"'");
        if (name.len > 0) try names.append(arena, try protocol.internalToolName(arena, name));
    }
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn byName(_: void, a: Definition, b: Definition) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The section of the system prompt that lists the agents.
pub fn section(arena: Allocator, definitions: []const Definition) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "The agents that `agent__spawn` can start:\n");
    for (definitions) |definition| {
        var words = std.mem.tokenizeAny(u8, definition.description, " \n\t");
        try out.print(arena, "\n- {s}:", .{definition.name});
        while (words.next()) |word| try out.print(arena, " {s}", .{word});
    }
    return out.items;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

fn isChange(entry: []const u8) bool {
    return entry.len > 1 and (entry[0] == '+' or entry[0] == '-');
}

fn applyToolChange(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    name: []const u8,
    add: bool,
) Allocator.Error!void {
    if (add) {
        if (!contains(list.items, name)) try list.append(arena, name);
    } else for (list.items, 0..) |other, index| {
        if (std.mem.eql(u8, other, name)) {
            _ = list.orderedRemove(index);
            break;
        }
    }
}

/// `over` on top of `under`: a list of only `+name` and `-name` entries
/// goes after `under`. Any other list replaces it.
fn layerTools(
    arena: Allocator,
    under: ?[]const []const u8,
    over: []const []const u8,
) Allocator.Error![]const []const u8 {
    const below = under orelse return over;
    if (over.len == 0) return over;
    for (over) |entry| if (!isChange(entry)) return over;
    if (below.len > 0) return std.mem.concat(arena, []const u8, &.{ below, over });
    // An empty list has no plain name to mark it as a list that replaces.
    var names: std.ArrayList([]const u8) = .empty;
    for (over) |entry| try applyToolChange(arena, &names, entry[1..], entry[0] == '+');
    return names.items;
}

/// Sets the tools of `definition` from `entries`. Plain names replace the
/// tools of `base`. Then each `+name` adds a tool and each `-name` removes
/// one, in order.
fn editTools(
    arena: Allocator,
    definition: *Definition,
    entries: []const []const u8,
    base: Definition,
) Allocator.Error!void {
    const plain = entries.len == 0 or for (entries) |entry| {
        if (!isChange(entry)) break true;
    } else false;
    var allowed: ?std.ArrayList([]const u8) = null;
    var without: std.ArrayList([]const u8) = .empty;
    if (plain) {
        allowed = .empty;
        for (entries) |entry| {
            if (!isChange(entry) and !contains(allowed.?.items, entry)) try allowed.?.append(arena, entry);
        }
    } else if (base.tools) |names| {
        allowed = .empty;
        try allowed.?.appendSlice(arena, names);
    } else try without.appendSlice(arena, base.without);
    for (entries) |entry| {
        if (!isChange(entry)) continue;
        const list = if (allowed) |*names| names else &without;
        try applyToolChange(arena, list, entry[1..], (entry[0] == '+') == (allowed != null));
    }
    definition.tools = if (allowed) |names| names.items else null;
    definition.without = without.items;
}
const testing = std.testing;

test "jig.agents limits apply to the named agent and are not inherited" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found: Found = .{ .definitions = &.{default}, .notices = &.{} };
    const resolved = try resolve(arena, found, &.{
        .{ .name = "default", .settings = .{ .limits = .{ .steps = 8, .time = 60 } } },
        .{ .name = "scout", .settings = .{ .description = "Looks.", .limits = .{ .steps = 3 } } },
    });
    try testing.expectEqual(WorkLimits{ .steps = 8, .time = 60 }, resolved.root.limits);
    const scout = try inherit(arena, resolved.definitions[1], resolved.root);
    try testing.expectEqual(WorkLimits{ .steps = 3 }, scout.limits);
    const over: WorkLimits = .{ .time = 5, .cost = 2 };
    try testing.expectEqual(WorkLimits{ .steps = 3, .time = 5, .cost = 2 }, scout.limits.with(over));
}

test "an agent file gives its name, description, tools, model, level and prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var notices: std.ArrayList([]const u8) = .empty;
    const definition = try parse(arena,
        \\---
        \\name: reviewer
        \\description: Reviews a change.
        \\tools: [read, "bash", agent.spawn]
        \\model: openai/gpt-5
        \\thinking: high
        \\---
        \\You review changes.
        \\
    , "file", "/a/reviewer.md", &notices);
    try testing.expectEqualStrings("reviewer", definition.name);
    try testing.expectEqualStrings("Reviews a change.", definition.description);
    try testing.expectEqual(3, definition.tools.?.len);
    try testing.expectEqualStrings("agent__spawn", definition.tools.?[2]);
    try testing.expectEqualStrings("read", definition.tools.?[0]);
    try testing.expectEqualStrings("bash", definition.tools.?[1]);
    try testing.expectEqualStrings("openai/gpt-5", definition.model.?);
    try testing.expectEqual(protocol.Level.high, definition.thinking.?);
    try testing.expectEqualStrings("You review changes.", definition.prompt);
    try testing.expectEqual(0, notices.items.len);

    const plain = try parse(arena, "Just a prompt.\n", "helper", "/a/helper.md", &notices);
    try testing.expectEqualStrings("helper", plain.name);
    try testing.expectEqual(null, plain.tools);
    try testing.expectEqualStrings("Just a prompt.", plain.prompt);

    const odd = try parse(arena, "---\nthinking: lots\n---\n", "odd", "/a/odd.md", &notices);
    try testing.expectEqual(null, odd.thinking);
    try testing.expectEqual(1, notices.items.len);
}

test "higher-priority agent wins, the default agent is built in unless overridden and list sorts by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "project/scout.md", "---\ndescription: The project's own.\n---\nLook around.\n" },
        .{ "global/scout.md", "---\ndescription: The global one.\n---\n" },
        .{ "global/a-writer.md", "---\ndescription: Writes.\n---\n" },
        .{ "global/bare.md", "No description.\n" },
        .{ "global/notes.txt", "not an agent" },
    };
    for (files) |file| {
        if (Io.Dir.path.dirname(file[0])) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const dirs: []const []const u8 = &.{
        try Io.Dir.path.join(arena, &.{ root, "project" }),
        try Io.Dir.path.join(arena, &.{ root, "missing" }),
        try Io.Dir.path.join(arena, &.{ root, "global" }),
        try Io.Dir.path.join(arena, &.{ root, "project" }),
        try Io.Dir.path.join(arena, &.{ root, "global", "..", "project" }),
    };
    const found = try find(arena, io, dirs);
    try testing.expectEqual(4, found.definitions.len);
    try testing.expectEqualStrings("a-writer", found.definitions[0].name);
    try testing.expectEqualStrings("bare", found.definitions[1].name);
    try testing.expectEqualStrings("default", found.definitions[2].name);
    try testing.expectEqualStrings("scout", found.definitions[3].name);
    try testing.expectEqualStrings("The project's own.", found.definitions[3].description);
    try testing.expectEqual(1, found.notices.len);
    try testing.expect(std.mem.find(u8, found.notices[0], "scout") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "project/default.md", .data = "---\ndescription: Mine.\n---\n" });
    const replaced = try find(arena, io, dirs);
    try testing.expectEqual(4, replaced.definitions.len);
    try testing.expectEqualStrings("Mine.", replaced.definitions[2].description);

    try tmp.dir.writeFile(io, .{ .sub_path = "project/default.md", .data = "Be brief.\n" });
    const bare_default = try find(arena, io, dirs);
    try testing.expectEqualStrings(default.description, bare_default.definitions[2].description);
    try testing.expectEqualStrings("Be brief.", bare_default.definitions[2].prompt);

    try tmp.dir.writeFile(io, .{ .sub_path = "project/default.md", .data = "Be \xff brief.\n" });
    const invalid = try find(arena, io, dirs);
    try testing.expectEqualStrings("Be \u{fffd} brief.", invalid.definitions[2].prompt);
}

test "an agent file that is too large or unreadable is left out with a notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const large = try arena.alloc(u8, file_bytes_max + 1);
    @memset(large, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "large.md", .data = large });
    try tmp.dir.writeFile(io, .{ .sub_path = "full.md", .data = large[0..file_bytes_max] });
    try tmp.dir.symLink(io, "missing", "link.md", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const found = try find(arena, io, &.{root});
    try testing.expectEqual(2, found.definitions.len);
    try testing.expectEqualStrings("full", found.definitions[1].name);
    try testing.expectEqual(2, found.notices.len);
    try testing.expectEqualStrings(
        try arena.print("cannot read the agent file {s}/large.md: it is larger than 256 KiB", .{root}),
        found.notices[0],
    );
    try testing.expectEqualStrings(
        try arena.print("cannot read the agent file {s}/link.md: FileNotFound", .{root}),
        found.notices[1],
    );
}

test "an agent may use the tools that its list allows" {
    const all: Definition = .{ .name = "a", .description = "" };
    try testing.expect(all.mayUse("bash"));
    const listed: Definition = .{ .name = "a", .description = "", .tools = &.{"read"} };
    try testing.expect(listed.mayUse("read"));
    try testing.expect(!listed.mayUse("bash"));
    const without: Definition = .{ .name = "a", .description = "", .without = &.{"agent"} };
    try testing.expect(without.mayUse("bash"));
    try testing.expect(!without.mayUse("agent"));
}

test "a tools list of only + and - entries changes the tools of the parent agent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]Definition{
        default,
        .{ .name = "lister", .description = "Lists.", .tools = &.{ "read", "+edit", "-read" } },
        .{ .name = "reviewer", .description = "Reviews.", .tools = &.{ "read", "bash" } },
        .{ .name = "scout", .description = "Looks.", .tools = &.{"-bash"} },
        .{ .name = "silent", .description = "Says nothing.", .tools = &.{} },
        .{ .name = "writer", .description = "Writes." },
    };
    const resolved = try resolve(arena, .{ .definitions = &files, .notices = &.{} }, &.{
        .{ .name = "default", .settings = .{ .tools = &.{"-agent"} } },
        .{ .name = "reviewer", .settings = .{ .tools = &.{"+edit"} } },
        .{ .name = "silent", .settings = .{ .tools = &.{ "+edit", "+read", "-edit" } } },
    });
    const root = resolved.root;
    try testing.expect(root.mayUse("bash"));
    try testing.expect(!root.mayUse("agent"));
    const set = resolved.definitions;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"edit"}), (try inherit(arena, set[1], root)).tools.?);
    const reviewer = try inherit(arena, set[2], root);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "read", "bash", "edit" }), reviewer.tools.?);
    const scout = try inherit(arena, set[3], root);
    try testing.expect(scout.mayUse("read"));
    try testing.expect(!scout.mayUse("bash"));
    try testing.expect(!scout.mayUse("agent"));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read"}), (try inherit(arena, set[4], root)).tools.?);
    const writer = try inherit(arena, set[5], root);
    try testing.expect(writer.mayUse("bash"));
    try testing.expect(!writer.mayUse("agent"));

    const below = try inherit(arena, set[3], reviewer);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "read", "edit" }), below.tools.?);
}

test "an agent takes the fields that jig.agents sets over those of its file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]Definition{
        default,
        .{ .name = "reviewer", .description = "Reviews.", .model = "a/b", .prompt = "Review.", .path = "/r.md" },
        .{ .name = "scout", .description = "Looks.", .path = "/s.md" },
        .{ .name = "bare", .description = "", .prompt = "Bare.", .path = "/b.md" },
        .{ .name = "mute", .description = "", .path = "/m.md" },
    };
    const resolved = try resolve(arena, .{ .definitions = &files, .notices = &.{} }, &.{
        .{ .name = "bare", .settings = .{ .description = "Has one now." } },
        .{ .name = "reviewer", .settings = .{ .model = "c/d" } },
        .{ .name = "default", .settings = .{ .tools = &.{"read"}, .thinking = .high, .prompt = "Be brief." } },
        .{ .name = "helper", .settings = .{ .description = "Helps.", .prompt = "Help." } },
        .{ .name = "nameless", .settings = .{ .model = "e/f" } },
    });
    const set = resolved.definitions[1..];
    try testing.expectEqual(5, resolved.definitions.len);
    try testing.expectEqualStrings("Has one now.", resolved.definitions[0].description);
    try testing.expectEqualStrings("Bare.", resolved.definitions[0].prompt);
    try testing.expectEqualStrings("default", set[0].name);
    try testing.expectEqualStrings(default.description, set[0].description);
    try testing.expectEqualStrings("read", set[0].tools.?[0]);
    try testing.expectEqualStrings("Be brief.", resolved.root.prompt);
    try testing.expectEqual(protocol.Level.high, resolved.root.thinking.?);
    try testing.expectEqualStrings("helper", set[1].name);
    try testing.expectEqualStrings("Help.", set[1].prompt);
    try testing.expectEqual(null, set[1].tools);
    try testing.expectEqualStrings("reviewer", set[2].name);
    try testing.expectEqualStrings("c/d", set[2].model.?);
    try testing.expectEqualStrings("Review.", set[2].prompt);
    try testing.expectEqual(null, set[2].thinking);
    try testing.expectEqualStrings("scout", set[3].name);
    try testing.expectEqualStrings("", set[3].prompt);
    try testing.expectEqual(2, resolved.notices.len);
    try testing.expect(std.mem.find(u8, resolved.notices[0], "mute in /m.md") != null);
    try testing.expect(std.mem.find(u8, resolved.notices[1], "jig.agents.nameless") != null);

    const from_file: Definition = .{
        .name = "default",
        .description = "Custom.",
        .tools = &.{"read"},
        .model = "a/b",
        .thinking = .low,
        .prompt = "Custom prompt.",
        .path = "/default.md",
    };
    const untouched = try resolve(
        arena,
        .{ .definitions = &.{from_file}, .notices = &.{} },
        &.{.{ .name = "default", .settings = .{} }},
    );
    try testing.expectEqual(0, untouched.notices.len);
    try testing.expectEqualDeep(from_file, untouched.root);
}

test "an agent takes each field that it leaves unset from its parent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parent: Definition = .{
        .name = "reviewer",
        .description = "Reviews.",
        .tools = &.{"read"},
        .model = "a/b",
        .thinking = .high,
        .prompt = "Review.",
    };
    const scout = try inherit(arena, .{ .name = "scout", .description = "Looks." }, parent);
    try testing.expectEqualStrings("scout", scout.name);
    try testing.expectEqualStrings("Looks.", scout.description);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"read"}), scout.tools.?);
    try testing.expectEqualStrings("a/b", scout.model.?);
    try testing.expectEqual(protocol.Level.high, scout.thinking.?);
    try testing.expectEqualStrings("Review.", scout.prompt);

    const own: Definition = .{
        .name = "own",
        .description = "Own.",
        .model = "c/d",
        .thinking = .low,
        .prompt = "Mine.",
    };
    const kept = try inherit(arena, own, parent);
    try testing.expectEqualStrings("c/d", kept.model.?);
    try testing.expectEqual(protocol.Level.low, kept.thinking.?);
    try testing.expectEqualStrings("Mine.", kept.prompt);
}

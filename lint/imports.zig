const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "imports";

pub const Module = struct {
    name: []const u8,
    may_import: []const []const u8 = &.{},
};

pub const Edge = struct {
    from: []const u8,
    to: []const u8,
};

pub const Link = struct {
    from: []const u8,
    to: []const u8,
    imports: u32,

    fn lessThan(_: void, a: Link, b: Link) bool {
        return switch (std.mem.order(u8, a.from, b.from)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.to, b.to),
        };
    }
};

/// The imports between modules, one link for each pair of modules, sorted
/// by importer and then by imported module. Skipped files, files in no
/// module and imports within a module are left out.
pub fn links(arena: Allocator, config: Config, sources: []const Source) Allocator.Error![]const Link {
    var found: std.ArrayList(Link) = .empty;
    for (sources) |source| {
        if (contains(config.skip, source.path)) continue;
        const from = moduleOf(config, source.path) orelse continue;
        for (try importsOf(arena, source.path, source.ast)) |import| {
            if (contains(config.skip, import.path)) continue;
            const to = moduleOf(config, import.path) orelse continue;
            if (std.mem.eql(u8, from.name, to.name)) continue;
            for (found.items) |*link| {
                if (std.mem.eql(u8, link.from, from.name) and std.mem.eql(u8, link.to, to.name)) {
                    link.imports += 1;
                    break;
                }
            } else try found.append(arena, .{ .from = from.name, .to = to.name, .imports = 1 });
        }
    }

    std.mem.sort(Link, found.items, {}, Link.lessThan);
    return found.items;
}

pub const Config = struct {
    root: []const u8,
    skip: []const []const u8 = &.{},
    modules: []const Module,
    edges: []const Edge = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    for (try ctx.sources.get(arena, io, config.root)) |source| {
        try checkFile(arena, config, source.path, source.ast, findings);
    }
}

fn checkFile(
    arena: Allocator,
    config: Config,
    path: []const u8,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) Allocator.Error!void {
    if (contains(config.skip, path)) return;
    const shown = try arena.print("{s}/{s}", .{ config.root, path });
    const from = moduleOf(config, path) orelse {
        const message = "the file is in no module";
        try findings.append(arena, .{ .code = code, .path = shown, .line = 1, .message = message });
        return;
    };

    for (try importsOf(arena, path, ast)) |import| {
        if (contains(config.skip, import.path) or allowed(config, path, from, import.path)) continue;
        try findings.append(arena, .{
            .code = code,
            .path = shown,
            .line = ast.tokenLocation(0, import.token).line + 1,
            .message = try arena.print("{s}/ may not import {s}", .{ from.name, import.path }),
        });
    }
}

const Import = struct {
    token: Ast.TokenIndex,
    path: []const u8,
};

fn importsOf(arena: Allocator, path: []const u8, ast: Ast) Allocator.Error![]const Import {
    var found: std.ArrayList(Import) = .empty;
    const tags = ast.tokens.items(.tag);
    for (tags, 0..) |tag, index| {
        if (tag != .builtin or index + 2 >= tags.len) continue;
        if (tags[index + 1] != .l_paren or tags[index + 2] != .string_literal) continue;
        if (!std.mem.eql(u8, ast.tokenSlice(@intCast(index)), "@import")) continue;
        const literal = ast.tokenSlice(@intCast(index + 2));
        const target = literal[1 .. literal.len - 1];
        if (!std.mem.endsWith(u8, target, ".zig")) continue;
        const resolved = try resolve(arena, path, target) orelse continue;
        try found.append(arena, .{ .token = @intCast(index), .path = resolved });
    }

    return found.items;
}

const code = "J003";

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

fn moduleOf(config: Config, path: []const u8) ?Module {
    const end = std.mem.findScalar(u8, path, '/') orelse return null;
    for (config.modules) |module| if (std.mem.eql(u8, module.name, path[0..end])) return module;
    return null;
}

fn allowed(config: Config, path: []const u8, from: Module, target: []const u8) bool {
    const to = moduleOf(config, target) orelse return false;
    if (std.mem.eql(u8, from.name, to.name)) return true;
    for (from.may_import) |entry| if (names(entry, to, target)) return true;
    for (config.edges) |edge| {
        if (!std.mem.eql(u8, edge.from, path) and !std.mem.eql(u8, edge.from, from.name)) continue;
        if (names(edge.to, to, target)) return true;
    }

    return false;
}

fn names(entry: []const u8, module: Module, path: []const u8) bool {
    return std.mem.eql(u8, entry, module.name) or std.mem.eql(u8, entry, path);
}

fn resolve(arena: Allocator, path: []const u8, target: []const u8) Allocator.Error!?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var dirs = std.mem.tokenizeScalar(u8, path, '/');
    while (dirs.next()) |part| if (dirs.peek() != null) try parts.append(arena, part);
    var steps = std.mem.tokenizeScalar(u8, target, '/');
    while (steps.next()) |step| {
        if (std.mem.eql(u8, step, ".")) continue;
        if (std.mem.eql(u8, step, "..")) {
            if (parts.pop() == null) return null;
            continue;
        }

        try parts.append(arena, step);
    }

    return try std.mem.join(arena, "/", parts.items);
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .skip = &.{ "main.zig", "testing.zig" },
    .modules = &.{
        .{ .name = "base" },
        .{ .name = "session", .may_import = &.{ "base", "providers/provider.zig" } },
        .{ .name = "providers", .may_import = &.{"base"} },
        .{ .name = "lua", .may_import = &.{"base"} },
        .{ .name = "tools", .may_import = &.{"base"} },
        .{ .name = "tui", .may_import = &.{ "base", "session/list.zig" } },
    },
    .edges = &.{.{ .from = "tools/lua.zig", .to = "lua" }},
};

fn findingsOf(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    const ast: Ast = try .parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, test_config, path, ast, &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

test "imports within a module and of modules it may import pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), "tui/view/row.zig",
        \\const std = @import("std");
        \\const vaxis = @import("vaxis");
        \\const style = @import("style.zig");
        \\const tui = @import("../tui.zig");
        \\const owned = @import("../../base/owned.zig");
        \\const list = @import("../../session/list.zig");
        \\const lua = @import("../../lua/lua.h");
        \\
    );
    try testing.expectEqual(0, found.len);
}

test "an import of a module the importer may not import names the edge" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), "tui/tui.zig",
        \\const std = @import("std");
        \\const Journal = @import("../session/Journal.zig");
        \\const tools = @import("../tools/tools.zig");
        \\
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("J003: src/tui/tui.zig:2: tui/ may not import session/Journal.zig", found[0]);
    try testing.expectEqualStrings("J003: src/tui/tui.zig:3: tui/ may not import tools/tools.zig", found[1]);
}

test "a module may import only the named files of another module" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), "session/Journal.zig",
        \\const provider = @import("../providers/provider.zig");
        \\const models = @import("../providers/models.zig");
        \\
    );
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J003: src/session/Journal.zig:2: session/ may not import providers/models.zig",
        found[0],
    );
}

test "an edge lets one file import a module that the rest of its module may not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "const lua = @import(\"../lua/lua.zig\");\n";
    try testing.expectEqual(0, (try findingsOf(arena, "tools/lua.zig", source)).len);
    try testing.expectEqual(1, (try findingsOf(arena, "tools/bash.zig", source)).len);
}

test "an import in a test follows the same rules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), "providers/fake.zig",
        \\const std = @import("std");
        \\
        \\test "the agent script starts a child agent" {
        \\    const agent = @import("../tools/agent.zig");
        \\    _ = agent;
        \\}
        \\
    );
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J003: src/providers/fake.zig:4: providers/ may not import tools/agent.zig",
        found[0],
    );
}

test "the imports of a skipped file and imports of it are not checked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try findingsOf(arena, "main.zig", "const tui = @import(\"tui/tui.zig\");\n")).len);
    try testing.expectEqual(0, (try findingsOf(arena, "tui/tui.zig", "const t = @import(\"../testing.zig\");\n")).len);
}

test "links count the imports from each module to each other module" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]struct { []const u8, [:0]const u8 }{
        .{ "tui/tui.zig", "const a = @import(\"../base/a.zig\");\nconst l = @import(\"../session/list.zig\");\n" },
        .{ "tui/view/row.zig", "const a = @import(\"../../base/a.zig\");\nconst t = @import(\"../tui.zig\");\n" },
        .{ "tools/lua.zig", "const lua = @import(\"../lua/lua.zig\");\nconst s = @import(\"../stray.zig\");\n" },
        .{ "main.zig", "const tui = @import(\"tui/tui.zig\");\n" },
        .{ "base/a.zig", "const t = @import(\"../testing.zig\");\n" },
    };
    var sources: [files.len]Source = undefined;
    for (files, &sources) |file, *source| {
        source.* = .{ .path = file[0], .ast = try Ast.parse(arena, file[1], .{}) };
    }

    const found = try links(arena, test_config, &sources);
    try testing.expectEqual(3, found.len);
    try testing.expectEqualDeep(Link{ .from = "tools", .to = "lua", .imports = 1 }, found[0]);
    try testing.expectEqualDeep(Link{ .from = "tui", .to = "base", .imports = 2 }, found[1]);
    try testing.expectEqualDeep(Link{ .from = "tui", .to = "session", .imports = 1 }, found[2]);
}

test "a file outside every module and an import of one are reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outside = try findingsOf(arena, "stray.zig", "const std = @import(\"std\");\n");
    try testing.expectEqual(1, outside.len);
    try testing.expectEqualStrings("J003: src/stray.zig:1: the file is in no module", outside[0]);
    const imported = try findingsOf(arena, "tui/tui.zig", "const stray = @import(\"../stray.zig\");\n");
    try testing.expectEqual(1, imported.len);
    try testing.expectEqualStrings("J003: src/tui/tui.zig:1: tui/ may not import stray.zig", imported[0]);
}

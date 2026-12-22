//! Writes facts about jig's source for review: Markdown pages and a
//! `facts.json` with a stable shape, so two runs can be compared.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const imports = @import("imports.zig");
const protocol = @import("protocol.zig");
const Source = @import("Source.zig");

const Config = struct {
    imports: imports.Config,
};

pub const Facts = struct {
    imports: Imports,
    files: []const Facts.File,
    protocol: protocol.Protocol,

    pub const Imports = struct {
        layers: []const imports.Module,
        exceptions: []const imports.Edge,
        links: []const imports.Link,
    };

    pub const File = struct {
        path: []const u8,
        lines: u32,
        tests: u32,

        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 3) fatal("usage: review CONFIG DIR", .{});
    const source = Io.Dir.cwd().readFileAllocOptions(io, argv[1], arena, .limited(1 << 20), .of(u8), 0) catch |err|
        fatal("{s}: {t}", .{ argv[1], err });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(argv[1]);
            std.process.exit(2);
        },
    };

    const sources = Source.all(arena, io, config.imports.root) catch |err|
        fatal("{s}: {t}", .{ config.imports.root, err });
    const facts: Facts = .{ .imports = .{
        .layers = config.imports.modules,
        .exceptions = config.imports.edges,
        .links = try imports.links(arena, config.imports, sources),
    }, .files = try files(arena, sources), .protocol = try readProtocol(arena, sources) };

    var json: Io.Writer.Allocating = .init(arena);
    try writeJson(&json.writer, facts);
    var page: Io.Writer.Allocating = .init(arena);
    try writeImports(&page.writer, facts.imports);
    var dir = try Io.Dir.cwd().createDirPathOpen(io, argv[2], .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "facts.json", .data = json.written() });
    try dir.writeFile(io, .{ .sub_path = "imports.md", .data = page.written() });
}

fn readProtocol(arena: Allocator, sources: []const Source) !protocol.Protocol {
    for (sources) |*source| {
        if (!std.mem.eql(u8, source.path, protocol_path)) continue;
        return protocol.read(arena, &source.ast) catch |err| fatal("{s}: {t}", .{ protocol_path, err });
    }

    fatal("{s}: not found", .{protocol_path});
}

const protocol_path = "protocol/protocol.zig";

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
}

/// Each source file with its number of lines and the number of lines in its
/// top-level test declarations, sorted by path.
pub fn files(arena: Allocator, sources: []const Source) Allocator.Error![]const Facts.File {
    const listed = try arena.alloc(Facts.File, sources.len);
    for (sources, listed) |source, *file| {
        const ast = &source.ast;
        const text = ast.source;
        var lines: u32 = @intCast(std.mem.countScalar(u8, text, '\n'));
        if (text.len > 0 and text[text.len - 1] != '\n') lines += 1;

        var tests: u32 = 0;
        var prev_last: ?usize = null;
        for (ast.rootDecls()) |decl| {
            if (ast.nodeTag(decl) != .test_decl) continue;
            const first = ast.tokenStart(ast.firstToken(decl));
            const last = ast.tokenStart(ast.lastToken(decl));
            const same_line = if (prev_last) |prev|
                std.mem.findScalar(u8, text[prev..first], '\n') == null
            else
                false;
            tests += @intCast(std.mem.countScalar(u8, text[first..last], '\n') + @intFromBool(!same_line));
            prev_last = last;
        }
        std.debug.assert(tests <= lines);

        file.* = .{ .path = source.path, .lines = lines, .tests = tests };
    }

    std.mem.sort(Facts.File, listed, {}, Facts.File.lessThan);
    return listed;
}

/// Writes `facts` as indented JSON with a final newline.
pub fn writeJson(writer: *Io.Writer, facts: Facts) Io.Writer.Error!void {
    try writer.print("{f}\n", .{std.json.fmt(facts, .{ .whitespace = .indent_2 })});
}

/// Writes the import facts as a Markdown page of tables.
pub fn writeImports(writer: *Io.Writer, facts: Facts.Imports) Io.Writer.Error!void {
    try writer.writeAll("# Module imports\n\n## Layers\n\n| Module | May import |\n| --- | --- |\n");
    for (facts.layers) |layer| {
        try writer.print("| {s} |", .{layer.name});
        for (layer.may_import, 0..) |name, index| {
            try writer.print("{s} {s}", .{ if (index == 0) "" else ",", name });
        }
        try writer.writeAll(" |\n");
    }

    try writer.writeAll("\n## Exceptions\n\n| File | Imports |\n| --- | --- |\n");
    for (facts.exceptions) |edge| try writer.print("| {s} | {s} |\n", .{ edge.from, edge.to });
    try writer.writeAll("\n## Imports between modules\n\n| From | To | Imports |\n| --- | --- | --- |\n");
    for (facts.links) |link| try writer.print("| {s} | {s} | {d} |\n", .{ link.from, link.to, link.imports });
}

const testing = std.testing;

test {
    _ = protocol;
}

const test_facts: Facts = .{ .imports = .{
    .layers = &.{
        .{ .name = "base" },
        .{ .name = "tools", .may_import = &.{"base"} },
        .{ .name = "tui", .may_import = &.{ "base", "session/list.zig" } },
    },
    .exceptions = &.{.{ .from = "tools/lua.zig", .to = "lua" }},
    .links = &.{
        .{ .from = "tools", .to = "base", .imports = 3 },
        .{ .from = "tui", .to = "base", .imports = 2 },
    },
}, .files = &.{
    .{ .path = "base/list.zig", .lines = 40, .tests = 15 },
    .{ .path = "main.zig", .lines = 12, .tests = 0 },
}, .protocol = .{
    .requests = &.{.{ .name = "detach", .doc = "Detaches.", .type = "" }},
    .results = &.{},
    .errors = &.{},
    .messages = &.{},
} };

test "the facts are JSON with the layers, exceptions, links, files and protocol in order" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, test_facts);
    try testing.expectEqualStrings(
        \\{
        \\  "imports": {
        \\    "layers": [
        \\      {
        \\        "name": "base",
        \\        "may_import": []
        \\      },
        \\      {
        \\        "name": "tools",
        \\        "may_import": [
        \\          "base"
        \\        ]
        \\      },
        \\      {
        \\        "name": "tui",
        \\        "may_import": [
        \\          "base",
        \\          "session/list.zig"
        \\        ]
        \\      }
        \\    ],
        \\    "exceptions": [
        \\      {
        \\        "from": "tools/lua.zig",
        \\        "to": "lua"
        \\      }
        \\    ],
        \\    "links": [
        \\      {
        \\        "from": "tools",
        \\        "to": "base",
        \\        "imports": 3
        \\      },
        \\      {
        \\        "from": "tui",
        \\        "to": "base",
        \\        "imports": 2
        \\      }
        \\    ]
        \\  },
        \\  "files": [
        \\    {
        \\      "path": "base/list.zig",
        \\      "lines": 40,
        \\      "tests": 15
        \\    },
        \\    {
        \\      "path": "main.zig",
        \\      "lines": 12,
        \\      "tests": 0
        \\    }
        \\  ],
        \\  "protocol": {
        \\    "requests": [
        \\      {
        \\        "name": "detach",
        \\        "doc": "Detaches.",
        \\        "type": ""
        \\      }
        \\    ],
        \\    "results": [],
        \\    "errors": [],
        \\    "messages": []
        \\  }
        \\}
        \\
    , out.written());
}

test "the imports page has a table each for layers, exceptions and links" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeImports(&out.writer, test_facts.imports);
    try testing.expectEqualStrings(
        \\# Module imports
        \\
        \\## Layers
        \\
        \\| Module | May import |
        \\| --- | --- |
        \\| base | |
        \\| tools | base |
        \\| tui | base, session/list.zig |
        \\
        \\## Exceptions
        \\
        \\| File | Imports |
        \\| --- | --- |
        \\| tools/lua.zig | lua |
        \\
        \\## Imports between modules
        \\
        \\| From | To | Imports |
        \\| --- | --- | --- |
        \\| tools | base | 3 |
        \\| tui | base | 2 |
        \\
    , out.written());
}

test "each source file is listed by path with its line count and its test lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tested =
        \\const a = 1;
        \\
        \\test "one" {
        \\    try check(a);
        \\}
        \\
        \\test {}
        \\test {} test {}
        \\
    ;
    const sources: []const Source = &.{
        .{ .path = "tui/tui.zig", .ast = try std.zig.Ast.parse(arena, tested, .{}) },
        .{ .path = "base/list.zig", .ast = try std.zig.Ast.parse(arena, "const a = 1;", .{}) },
        .{ .path = "main.zig", .ast = try std.zig.Ast.parse(arena, "", .{}) },
    };
    const listed = try files(arena, sources);
    try testing.expectEqual(3, listed.len);
    try testing.expectEqualStrings("base/list.zig", listed[0].path);
    try testing.expectEqual(1, listed[0].lines);
    try testing.expectEqual(0, listed[0].tests);
    try testing.expectEqualStrings("main.zig", listed[1].path);
    try testing.expectEqual(0, listed[1].lines);
    try testing.expectEqual(0, listed[1].tests);
    try testing.expectEqualStrings("tui/tui.zig", listed[2].path);
    try testing.expectEqual(8, listed[2].lines);
    try testing.expectEqual(5, listed[2].tests);
}

//! Writes facts about jig's source for review: Markdown pages and a
//! `facts.json` with a stable shape, so two runs can be compared.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const imports = @import("imports.zig");
const Source = @import("Source.zig");

const Config = struct {
    imports: imports.Config,
};

pub const Facts = struct {
    imports: Imports,

    pub const Imports = struct {
        layers: []const imports.Module,
        exceptions: []const imports.Edge,
        links: []const imports.Link,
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
    } };

    var json: Io.Writer.Allocating = .init(arena);
    try writeJson(&json.writer, facts);
    var page: Io.Writer.Allocating = .init(arena);
    try writeImports(&page.writer, facts.imports);
    var dir = try Io.Dir.cwd().createDirPathOpen(io, argv[2], .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "facts.json", .data = json.written() });
    try dir.writeFile(io, .{ .sub_path = "imports.md", .data = page.written() });
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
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
} };

test "the facts are JSON with the layers, exceptions and links in order" {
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

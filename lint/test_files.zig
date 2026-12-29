//! A filtered test run compiles only the tests of the files that the test
//! root imports, so the root names every file with tests.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "test_files";

pub const Config = struct {
    root: []const u8,
    /// The file in `root` whose `test` block imports the others.
    main: []const u8,
    skip: []const []const u8 = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    try checkSources(ctx.arena, config, try ctx.sources.get(ctx.arena, ctx.io, config.root), findings);
}

fn checkSources(
    arena: Allocator,
    config: Config,
    sources: []const Source,
    findings: *std.ArrayList(Finding),
) !void {
    const main = for (sources) |source| {
        if (std.mem.eql(u8, source.path, config.main)) break source;
    } else return error.FileNotFound;
    var imported: std.StringHashMapUnmanaged(void) = .empty;
    const main_tests = try Source.testSpans(arena, main.ast);
    for (main.ast.tokens.items(.tag), 0..) |tag, index| {
        if (tag != .string_literal or !Source.within(main_tests, @intCast(index))) continue;
        if (index < 2 or !std.mem.eql(u8, main.ast.tokenSlice(@intCast(index - 2)), "@import")) continue;
        try imported.put(arena, std.mem.trim(u8, main.ast.tokenSlice(@intCast(index)), "\""), {});
    }
    sources: for (sources) |source| {
        if (std.mem.eql(u8, source.path, config.main) or imported.contains(source.path)) continue;
        for (config.skip) |skipped| if (std.mem.eql(u8, source.path, skipped)) continue :sources;
        if ((try Source.testSpans(arena, source.ast)).len == 0) continue;
        try findings.append(arena, .{
            .code = "J020",
            .path = try arena.print("{s}/{s}", .{ config.root, source.path }),
            .line = 1,
            .message = try arena.print(
                "a filtered test run skips this file: import it in the test block of {s}/{s}",
                .{ config.root, config.main },
            ),
        });
    }
}

const testing = std.testing;

test "a file with tests that the test root does not import is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with_test = "test \"x\" {}\n";
    const sources = [_]Source{
        .{ .path = "main.zig", .ast = try .parse(arena,
            \\const other = @import("other.zig");
            \\test {
            \\    _ = @import("listed.zig");
            \\    _ = "other.zig";
            \\}
            \\
        , .{}) },
        .{ .path = "listed.zig", .ast = try .parse(arena, with_test, .{}) },
        .{ .path = "other.zig", .ast = try .parse(arena, with_test, .{}) },
        .{ .path = "plain.zig", .ast = try .parse(arena, "const x = 1;\n", .{}) },
        .{ .path = "skipped.zig", .ast = try .parse(arena, with_test, .{}) },
    };
    var findings: std.ArrayList(Finding) = .empty;
    const config: Config = .{ .root = "src", .main = "main.zig", .skip = &.{"skipped.zig"} };
    try checkSources(arena, config, &sources, &findings);
    try testing.expectEqual(1, findings.items.len);
    try testing.expectEqualStrings(
        "J020: src/other.zig:1: a filtered test run skips this file: import it in the test block of src/main.zig",
        try arena.print("{f}", .{findings.items[0]}),
    );
}

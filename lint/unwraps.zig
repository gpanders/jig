//! Counts `.?` and `orelse unreachable` outside tests against the same baseline.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "unwraps";

pub const Config = struct {
    root: []const u8,
    data: []const u8,
    skip: []const []const u8 = &.{},
};

pub const Data = struct {
    baseline: []const Count = &.{},
};

pub const Count = struct {
    path: []const u8,
    unwraps: u32,
};

const code = "J011";

const Span = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn holds(self: Span, token: Ast.TokenIndex) bool {
        return self.first <= token and token <= self.last;
    }
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const data = try readData(arena, io, config.data);
    const sources = try Source.all(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = config.data, .key = "unwraps" };
    for (sources) |source| {
        if (isSkipped(config, source.path)) continue;
        if (try checkFile(arena, config, data, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    for (data.baseline) |entry| {
        if (!isSkipped(config, entry.path)) continue;
        try findings.append(arena, .{
            .code = code,
            .path = config.data,
            .line = 1,
            .message = try arena.print("the baseline lists skipped file {s}/{s}", .{ config.root, entry.path }),
        });
    }
    try table.missing(code, config.root, data.baseline, sources, findings);
}

fn isSkipped(config: Config, path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "_test.zig")) return true;
    for (config.skip) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
    }
    return false;
}

fn readData(arena: Allocator, io: Io, path: []const u8) !Data {
    const text = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(16 << 20), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Data, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(path);
            return err;
        },
    };
}

fn allowed(data: Data, path: []const u8) u32 {
    return for (data.baseline) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.unwraps;
    } else 0;
}

fn checkFile(
    arena: Allocator,
    config: Config,
    data: Data,
    path: []const u8,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) Allocator.Error!?usize {
    const lines = try unwrapLines(arena, ast);
    const limit = allowed(data, path);
    if (lines.len == limit) return null;

    const fix = if (lines.len > limit)
        "handle null explicitly, or justify with '// lint-ignore: J011 -- <reason>'"
    else
        try arena.print("lower it in {s}", .{config.data});
    try findings.append(arena, .{
        .code = code,
        .path = try arena.print("{s}/{s}", .{ config.root, path }),
        .line = if (lines.len > 0) lines[0] else 1,
        .message = try arena.print("{d} unjustified optional unwraps, the baseline allows {d}: {s}", .{
            lines.len,
            limit,
            fix,
        }),
    });
    return if (lines.len < limit) lines.len else null;
}

fn unwrapLines(arena: Allocator, ast: Ast) Allocator.Error![]const usize {
    var tests: std.ArrayList(Span) = .empty;
    for (ast.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .test_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        try tests.append(arena, .{ .first = ast.firstToken(node), .last = ast.lastToken(node) });
    }

    const justified = try justifiedLines(arena, ast);
    var lines: std.ArrayList(usize) = .empty;
    const main_tokens = ast.nodes.items(.main_token);
    for (ast.nodes.items(.tag), 0..) |tag, index| {
        if (tag == .@"orelse") {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            var fallback = ast.nodeData(node).node_and_node[1];
            while (ast.nodeTag(fallback) == .grouped_expression) {
                fallback = ast.nodeData(fallback).node_and_token[0];
            }
            if (ast.nodeTag(fallback) != .unreachable_literal) continue;
        } else if (tag != .unwrap_optional) continue;
        const token = main_tokens[index];
        if (within(tests.items, token)) continue;
        const line = ast.tokenLocation(0, token).line + 1;
        if (hasLine(justified, line) or (line > 1 and hasLine(justified, line - 1))) continue;
        try lines.append(arena, line);
    }
    return lines.items;
}

fn within(spans: []const Span, token: Ast.TokenIndex) bool {
    for (spans) |span| if (span.holds(token)) return true;
    return false;
}

fn hasLine(lines: []const usize, target: usize) bool {
    for (lines) |line| if (line == target) return true;
    return false;
}

fn justifiedLines(arena: Allocator, ast: Ast) Allocator.Error![]const usize {
    var lines: std.ArrayList(usize) = .empty;
    var number: usize = 1;
    var position: usize = 0;
    var gap_start: usize = 0;
    for (ast.tokens.items(.start), 0..) |start, index| {
        var gap_number = number + std.mem.countScalar(u8, ast.source[position..gap_start], '\n');
        var gap = std.mem.splitScalar(u8, ast.source[gap_start..start], '\n');
        while (gap.next()) |line| : (gap_number += 1) {
            const at = std.mem.find(u8, line, "//") orelse continue;
            const comment = std.mem.trimEnd(u8, line[at..], " \t\r");
            if (justifiesUnwrap(comment)) try lines.append(arena, gap_number);
        }

        number += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        gap_start = start + ast.tokenSlice(@intCast(index)).len;
    }
    return lines.items;
}

/// Returns true when `comment` is a justified `// lint-ignore` directive
/// covering `J011`, such as `// lint-ignore: J011 -- checked above`.
pub fn justifiesUnwrap(comment: []const u8) bool {
    const prefix = "// lint-ignore";
    if (!std.mem.startsWith(u8, comment, prefix)) return false;
    var rest = std.mem.trimStart(u8, comment[prefix.len..], " \t");
    if (std.mem.startsWith(u8, rest, ":")) {
        rest = std.mem.trimStart(u8, rest[1..], " \t");
    }
    var matches_code = false;
    while (rest.len > 0) {
        if (nextRuleCode(rest)) |found| {
            if (std.mem.eql(u8, found.code, code)) matches_code = true;
            rest = std.mem.trimStart(u8, found.rest, " \t");
            if (std.mem.startsWith(u8, rest, ",")) {
                rest = std.mem.trimStart(u8, rest[1..], " \t");
            }
            continue;
        }
        break;
    }
    if (!matches_code) return false;
    if (std.mem.startsWith(u8, rest, "--")) {
        return std.mem.trim(u8, rest[2..], " \t").len > 0;
    }
    return false;
}

const ParsedCode = struct { code: []const u8, rest: []const u8 };

fn nextRuleCode(text: []const u8) ?ParsedCode {
    if (text.len < 2 or text[0] != 'J') return null;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i == 1) return null;
    if (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != ',') return null;
    return .{ .code = text[0..i], .rest = text[i..] };
}

const testing = std.testing;

const test_config: Config = .{ .root = "src", .data = "lint/unwraps.zon" };

fn findingsOf(arena: Allocator, data: Data, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    const ast: Ast = try .parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, test_config, data, path, ast, &findings);
    const out = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, out) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return out;
}

test "unjustified optional unwraps outside tests fail, while tests and justified unwraps pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\const std = @import("std");
        \\
        \\fn bad(x: ?u32) u32 {
        \\    return x orelse (unreachable);
        \\}
        \\
        \\fn justified(x: ?u32, y: ?u32) u32 {
        \\    // lint-ignore: J011 -- invariant holds here
        \\    const a = x orelse unreachable;
        \\    const b = y.?; // lint-ignore: J011 -- checked by caller
        \\    return a + b;
        \\}
        \\
        \\fn bare(x: ?u32) u32 {
        \\    // lint-ignore: J011
        \\    return x.?;
        \\}
        \\
        \\test "tests may unwrap directly" {
        \\    const v: ?u32 = 1;
        \\    try std.testing.expectEqual(1, v orelse unreachable);
        \\}
        \\
        \\fn fallback(x: ?u32) u32 {
        \\    return x orelse 0;
        \\}
        \\
    ;
    const found = try findingsOf(arena, .{}, "core/x.zig", source);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J011: src/core/x.zig:4: 2 unjustified optional unwraps, the baseline allows 0: " ++
            "handle null explicitly, or justify with '// lint-ignore: J011 -- <reason>'",
        found[0],
    );

    const at_baseline = try findingsOf(
        arena,
        .{ .baseline = &.{.{ .path = "core/x.zig", .unwraps = 2 }} },
        "core/x.zig",
        source,
    );
    try testing.expectEqual(0, at_baseline.len);

    const below = try findingsOf(
        arena,
        .{ .baseline = &.{.{ .path = "core/x.zig", .unwraps = 3 }} },
        "core/x.zig",
        source,
    );
    try testing.expectEqual(1, below.len);
    try testing.expectEqualStrings(
        "J011: src/core/x.zig:4: 2 unjustified optional unwraps, the baseline allows 3: lower it in lint/unwraps.zon",
        below[0],
    );
}

test "justifiesUnwrap requires J011 and a non-empty reason after --" {
    try testing.expect(!justifiesUnwrap("// lint-ignore: J011"));
    try testing.expect(!justifiesUnwrap("// lint-ignore: J011 --   "));
    try testing.expect(!justifiesUnwrap("// lint-ignore: J010 -- other rule"));
    try testing.expect(!justifiesUnwrap("// lint-ignore: J011--no space"));
    try testing.expect(justifiesUnwrap("// lint-ignore: J011 -- checked above"));
    try testing.expect(justifiesUnwrap("// lint-ignore: J010, J011 -- checked above"));
}

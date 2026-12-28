const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "ignores";

pub const Config = struct {
    root: []const u8,
    data: []const u8,
};

pub const Data = struct {
    baseline: []const Count = &.{},
};

pub const Count = struct {
    path: []const u8,
    bare: u32,
};

const code = "J010";

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const data = try readData(arena, io, config.data);
    const sources = try Source.all(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = config.data, .key = "bare" };
    for (sources) |source| {
        if (try checkFile(arena, config, data, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(code, config.root, data.baseline, sources, findings);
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
        if (std.mem.eql(u8, entry.path, path)) break entry.bare;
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
    const lines = try bareLines(arena, ast);
    const limit = allowed(data, path);
    if (lines.len == limit) return null;

    const fix = if (lines.len > limit)
        "add a justification after '--' (for example // ziglint-ignore: Z026 -- reason)"
    else
        try arena.print("lower it in {s}", .{config.data});
    try findings.append(arena, .{
        .code = code,
        .path = try arena.print("{s}/{s}", .{ config.root, path }),
        .line = if (lines.len > 0) lines[0] else 1,
        .message = try arena.print("{d} bare ziglint-ignore directives, the baseline allows {d}: {s}", .{
            lines.len,
            limit,
            fix,
        }),
    });
    return if (lines.len < limit) lines.len else null;
}

fn bareLines(arena: Allocator, ast: Ast) Allocator.Error![]const usize {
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
            const is_ziglint = std.mem.startsWith(u8, comment, "// ziglint-ignore");
            const is_lint = std.mem.startsWith(u8, comment, "// lint-ignore");
            if (!is_ziglint and !is_lint) continue;
            if (!hasJustification(comment)) try lines.append(arena, gap_number);
        }

        number += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        gap_start = start + ast.tokenSlice(@intCast(index)).len;
    }
    return lines.items;
}

/// Returns true when `comment` (starting with `// ziglint-ignore` or
/// `// lint-ignore`) includes a non-empty justification after `--`, such as
/// `// ziglint-ignore: Z026 -- best-effort cleanup`.
pub fn hasJustification(comment: []const u8) bool {
    const rule_letter: u8, const after_prefix: []const u8 = if (std.mem.startsWith(u8, comment, "// ziglint-ignore"))
        .{ 'Z', comment["// ziglint-ignore".len..] }
    else if (std.mem.startsWith(u8, comment, "// lint-ignore"))
        .{ 'J', comment["// lint-ignore".len..] }
    else
        return false;
    var rest = std.mem.trimStart(u8, after_prefix, " \t");
    if (std.mem.startsWith(u8, rest, ":")) {
        rest = std.mem.trimStart(u8, rest[1..], " \t");
    }
    var saw_code = false;
    while (rest.len > 0) {
        if (isRuleCodePrefix(rest, rule_letter)) |after_code| {
            saw_code = true;
            rest = std.mem.trimStart(u8, after_code, " \t");
            if (std.mem.startsWith(u8, rest, ",")) {
                rest = std.mem.trimStart(u8, rest[1..], " \t");
                continue;
            }
            continue;
        }
        break;
    }
    if (!saw_code) return false;
    if (std.mem.startsWith(u8, rest, "--")) {
        rest = std.mem.trim(u8, rest[2..], " \t");
        return rest.len > 0;
    }
    return false;
}

fn isRuleCodePrefix(text: []const u8, letter: u8) ?[]const u8 {
    if (text.len < 2 or text[0] != letter) return null;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i == 1) return null;
    if (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != ',') return null;
    return text[i..];
}

const testing = std.testing;

test "hasJustification requires a reason after '--' following the ziglint rule codes" {
    try testing.expect(!hasJustification("// ziglint-ignore: Z026"));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026, Z030"));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026:"));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026: best-effort cleanup"));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026, Z030: test helper"));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026 --   "));
    try testing.expect(!hasJustification("// ziglint-ignore: Z026--reason"));
    try testing.expect(hasJustification("// ziglint-ignore: Z026 -- best-effort cleanup"));
    try testing.expect(hasJustification("// ziglint-ignore: Z026, Z030 -- test helper"));
    try testing.expect(!hasJustification("// lint-ignore: J011"));
    try testing.expect(hasJustification("// lint-ignore: J011 -- checked above"));
}

test "bare ziglint-ignore directives fail when above baseline and pass when justified" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config: Config = .{ .root = "src", .data = "lint/ignores.zon" };
    const source =
        \\pub fn f() void {
        \\    // ziglint-ignore: Z026 -- best-effort cleanup
        \\    _ = 1;
        \\    // ziglint-ignore: Z026
        \\    _ = 2;
        \\}
        \\
    ;
    const ast: Ast = try .parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, config, .{}, "x.zig", ast, &findings);
    try testing.expectEqual(@as(usize, 1), findings.items.len);
    try testing.expectEqual(@as(usize, 4), findings.items[0].line);
    try testing.expectEqualStrings("J010", findings.items[0].code);
}

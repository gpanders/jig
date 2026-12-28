const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "platform";

const baseline: Baseline = .{
    .code = "J008",
    .subject = "platform APIs",
    .fix = "use a cross-platform std API, or move the call behind a platform interface (AGENTS.md design goal 2)",
};

pub const Config = struct {
    root: []const u8,
    /// Dotted names of platform APIs, such as `std.posix`.
    paths: []const []const u8,
    baseline: []const Baseline.Count = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const sources = try Source.all(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = ctx.config_path, .section = name, .key = "uses" };
    for (sources) |source| {
        if (try checkFile(arena, config, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(baseline.code, config.root, config.baseline, sources, findings);
}

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !?usize {
    const tags = ast.tokens.items(.tag);
    var aliases: std.ArrayList([]const u8) = .empty;
    for (tags, 0..) |tag, index| {
        if (tag != .keyword_const or index + 3 >= tags.len) continue;
        if (tags[index + 1] != .identifier or tags[index + 2] != .equal) continue;
        var end: usize = pathEnd(config, ast, @intCast(index + 3)) orelse continue;
        while (end + 1 < tags.len and tags[end] == .period and tags[end + 1] == .identifier) end += 2;
        if (end < tags.len and tags[end] == .semicolon) try aliases.append(arena, ast.tokenSlice(@intCast(index + 1)));
    }

    var uses: std.ArrayList(Ast.TokenIndex) = .empty;
    for (tags, 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index);
        const used = pathEnd(config, ast, token) != null or declaresExtern(ast, token) or
            (tag == .identifier and index + 1 < tags.len and tags[index + 1] == .period and
                (index == 0 or tags[index - 1] != .period) and isAlias(aliases.items, ast.tokenSlice(token)));
        if (used) try uses.append(arena, token);
    }

    return baseline.check(arena, config.baseline, config.root, path, ast, uses.items, findings);
}

/// The token after a platform API path that starts at `token`, or null.
fn pathEnd(config: Config, ast: Ast, token: Ast.TokenIndex) ?usize {
    const tags = ast.tokens.items(.tag);
    if (token > 0 and tags[token - 1] == .period) return null;
    paths: for (config.paths) |path| {
        var at: usize = token;
        var segments = std.mem.splitScalar(u8, path, '.');
        while (segments.next()) |segment| {
            if (at > token) {
                if (at >= tags.len or tags[at] != .period) continue :paths;
                at += 1;
            }
            if (at >= tags.len or tags[at] != .identifier) continue :paths;
            if (!std.mem.eql(u8, ast.tokenSlice(@intCast(at)), segment)) continue :paths;
            at += 1;
        }
        return at;
    }

    return null;
}

/// Whether `token` starts the declaration of a C function or variable.
/// Imports of a WebAssembly module name their host, so they do not count.
fn declaresExtern(ast: Ast, token: Ast.TokenIndex) bool {
    const tags = ast.tokens.items(.tag);
    if (tags[token] != .keyword_extern) return false;
    var next = token + 1;
    if (tags[next] == .string_literal) {
        if (!std.mem.eql(u8, ast.tokenSlice(next), "\"c\"")) return false;
        next += 1;
    }
    if (tags[next] == .keyword_threadlocal) next += 1;
    return tags[next] == .keyword_fn or tags[next] == .keyword_var or tags[next] == .keyword_const;
}

fn isAlias(aliases: []const []const u8, identifier: []const u8) bool {
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias, identifier)) return true;
    }

    return false;
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .paths = &.{ "std.posix", "std.c", "std.Thread", "std.Io.Threaded", "Io.Threaded" },
    .baseline = &.{.{ .path = "net/http.zig", .uses = 8 }},
};

fn found(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

const sample =
    \\const std = @import("std");
    \\const posix = std.posix;
    \\const fs = std.fs;
    \\fn f() void {
    \\    _ = posix.getpid();
    \\    _ = std.c.getpid();
    \\    _ = fs.path.sep;
    \\    const system = std.posix.system;
    \\    _ = system.getpid();
    \\    const c: u8 = 'a';
    \\    _ = c;
    \\    _ = std.Thread.spawn;
    \\    _ = std.Io.Threaded.pipe2;
    \\    _ = Io.Threaded.pipe2;
    \\    _ = std.Io.Mutex;
    \\    _ = Io.Mutex;
    \\}
    \\
;

const c_sample =
    \\extern "c" fn getsid(pid: i32) i32;
    \\extern fn measure(at: u32) u32;
    \\const T = extern struct { a: u32 };
    \\pub extern "c" var environ: [*]u8;
    \\extern "c" threadlocal var errno: c_int;
    \\extern "host" fn take(out: [*]u8) void;
    \\
;

test "extern declarations count as uses of platform APIs, and extern types and host imports do not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(), "tui/tui.zig", c_sample);
    try testing.expectEqual(1, lines.len);
    try testing.expectStringStartsWith(lines[0], "J008: src/tui/tui.zig:1: 4 uses of platform APIs");
}

test "uses of platform APIs and their aliases count against the baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try found(arena, "net/http.zig", sample)).len);

    const lines = try found(arena, "tui/tui.zig", sample);
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings(
        "J008: src/tui/tui.zig:2: 8 uses of platform APIs, the baseline allows 0: " ++
            "use a cross-platform std API, or move the call behind a platform interface (AGENTS.md design goal 2)",
        lines[0],
    );
}

test "a file below its baseline is reported so the baseline only goes down" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(), "net/http.zig",
        \\const std = @import("std");
        \\const c = std.c;
        \\
    );
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings(
        "J008: src/net/http.zig:2: 1 uses of platform APIs, the baseline allows 8: lower it in lint/config.zon",
        lines[0],
    );
}

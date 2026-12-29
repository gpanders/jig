//! A switch that classifies the values of a union must name each one, so that
//! a new value does not get an answer that nobody chose.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "policies";

pub const Config = struct {
    root: []const u8,
    /// The file below `root` that declares the union.
    path: []const u8,
    /// The union's name.
    @"union": []const u8,
    /// Files below `root` that only tests use.
    skip: []const []const u8 = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const sources = try ctx.sources.get(arena, io, config.root);
    const tags = for (sources) |source| {
        if (std.mem.eql(u8, source.path, config.path)) break try tagsOf(arena, source.ast, config.@"union");
    } else return error.FileNotFound;
    sources: for (sources) |source| {
        for (config.skip) |skipped| if (std.mem.eql(u8, source.path, skipped)) continue :sources;
        const path = try arena.print("{s}/{s}", .{ config.root, source.path });
        try checkFile(arena, path, config.@"union", tags, source.ast, findings);
    }
}

const Tags = std.StringHashMapUnmanaged(void);

/// The field names of the container that `ast` declares as `declared`.
fn tagsOf(arena: Allocator, ast: Ast, declared: []const u8) !Tags {
    var tags: Tags = .empty;
    for (ast.rootDecls()) |decl| {
        const variable = ast.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, ast.tokenSlice(variable.ast.mut_token + 1), declared)) continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const init = variable.ast.init_node.unwrap() orelse continue;
        const container = ast.fullContainerDecl(&buffer, init) orelse continue;
        for (container.ast.members) |member| {
            const field = ast.fullContainerField(member) orelse continue;
            try tags.put(arena, ast.tokenSlice(field.ast.main_token), {});
        }
    }
    if (tags.count() == 0) return error.UnionNotFound;

    return tags;
}

fn checkFile(
    arena: Allocator,
    path: []const u8,
    union_name: []const u8,
    tags: Tags,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) !void {
    const tests = try Source.testSpans(arena, ast);
    for (0..ast.nodes.len) |index| {
        const full = ast.fullSwitch(@fromBackingInt(@intCast(index))) orelse continue;
        if (Source.within(tests, full.ast.switch_token)) continue;
        const token = constantElse(ast, tags, full.ast.cases) orelse continue;
        try findings.append(arena, .{
            .code = "J018",
            .path = path,
            .line = ast.tokenLocation(0, token).line + 1,
            .message = try arena.print(
                "else answers for each {s} that this switch does not name: name every {s} instead",
                .{ union_name, union_name },
            ),
        });
    }
}

/// The first token of the `else` case when it is `true` or `false` and each
/// other case names only `tags`.
fn constantElse(ast: Ast, tags: Tags, cases: []const Ast.Node.Index) ?Ast.TokenIndex {
    var constant: ?Ast.TokenIndex = null;
    for (cases) |node| {
        const case = ast.fullSwitchCase(node) orelse return null;
        if (case.ast.values.len == 0) {
            const answer = ast.getNodeSource(case.ast.target_expr);
            if (!std.mem.eql(u8, answer, "true") and !std.mem.eql(u8, answer, "false")) return null;
            constant = ast.firstToken(node);
        }
        for (case.ast.values) |value| {
            if (ast.nodeTag(value) != .enum_literal) return null;
            if (!tags.contains(ast.tokenSlice(ast.nodeMainToken(value)))) return null;
        }
    }

    return constant;
}

const testing = std.testing;

fn found(arena: Allocator, source: [:0]const u8) ![]const Finding {
    const declared: Ast = try .parse(arena,
        \\pub const Message = union(enum) {
        \\    text: []const u8,
        \\    ended,
        \\    notice: struct { level: u8 },
        \\    pub fn deinit(self: Message) void {
        \\        _ = self;
        \\    }
        \\};
        \\pub const Other = union(enum) { other: u8 };
        \\
    , .{});
    var findings: std.ArrayList(Finding) = .empty;
    const tags = try tagsOf(arena, declared, "Message");
    try checkFile(arena, "src/x.zig", "Message", tags, try Ast.parse(arena, source, .{}), &findings);
    return findings.items;
}

test "a switch that answers for every other message with a constant is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const findings = try found(arena,
        \\fn canDrop(tag: Tag) bool {
        \\    return switch (tag) {
        \\        .text, .ended => false,
        \\        else => true,
        \\    };
        \\}
        \\fn isShown(tag: Tag) bool {
        \\    return switch (tag) {
        \\        .notice => |notice| notice.level > 0,
        \\        else => false,
        \\    };
        \\}
        \\
    );
    try testing.expectEqual(2, findings.len);
    try testing.expectEqualStrings(
        "J018: src/x.zig:4: else answers for each Message that this switch does not name: name every Message instead",
        try arena.print("{f}", .{findings[0]}),
    );
    try testing.expectEqual(10, findings[1].line);
}

test "a switch that handles some messages, names other values, or is in a test is not reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const findings = try found(arena_state.allocator(),
        \\fn apply(message: Message) void {
        \\    switch (message) {
        \\        .text => show(),
        \\        else => {},
        \\    }
        \\}
        \\fn isKey(event: Event) bool {
        \\    return switch (event) {
        \\        .text, .key => true,
        \\        else => false,
        \\    };
        \\}
        \\test "x" {
        \\    const ended = switch (message) {
        \\        .ended => true,
        \\        else => false,
        \\    };
        \\}
        \\
    );
    try testing.expectEqual(0, findings.len);
}

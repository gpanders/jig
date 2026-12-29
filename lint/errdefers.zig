const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "errdefers";

pub const Config = struct {
    root: []const u8,
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    for (try ctx.sources.get(arena, io, config.root)) |source| {
        const path = try arena.print("{s}/{s}", .{ config.root, source.path });
        try checkFile(arena, path, source.ast, findings);
    }
}

fn checkFile(arena: Allocator, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !void {
    var functions: std.ArrayList(Function) = .empty;
    for (ast.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        try functions.append(arena, .{
            .span = .{ .first = ast.firstToken(node), .last = ast.lastToken(node) },
            .can_fail = canFail(ast, node),
        });
    }

    for (ast.tokens.items(.tag), 0..) |tag, index| {
        if (tag != .keyword_errdefer) continue;
        const token: Ast.TokenIndex = @intCast(index);
        const function = innermost(functions.items, token) orelse continue;
        if (function.can_fail) continue;
        try findings.append(arena, .{
            .code = "J017",
            .path = path,
            .line = ast.tokenLocation(0, token).line + 1,
            .message = "this errdefer never runs, because the function cannot return an error: " ++
                "move the fallible part into a function that returns an error union",
        });
    }
}

const Function = struct {
    span: Source.Span,
    can_fail: bool,
};

/// The smallest function that contains `token`, or null outside functions.
fn innermost(functions: []const Function, token: Ast.TokenIndex) ?Function {
    var smallest: ?Function = null;
    for (functions) |function| {
        if (!Source.within(&.{function.span}, token)) continue;
        if (smallest) |other| {
            if (function.span.first < other.span.first) continue;
        }
        smallest = function;
    }

    return smallest;
}

/// Whether the return type of `function` is an error union or an error set, is
/// named as one, or is computed, so that its syntax does not show whether it is one.
fn canFail(ast: Ast, function: Ast.Node.Index) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buffer, function) orelse return true;
    const return_type = proto.ast.return_type.unwrap() orelse return true;
    if (ast.tokenTag(ast.firstToken(return_type) - 1) == .bang) return true;
    const last = ast.tokenSlice(ast.lastToken(return_type));
    if (std.mem.eql(u8, last, "anyerror") or std.mem.endsWith(u8, last, "Error")) return true;
    return switch (ast.nodeTag(return_type)) {
        .error_union, .error_set_decl, .merge_error_sets => true,
        .call, .call_comma, .call_one, .call_one_comma => true,
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
}

const testing = std.testing;

fn found(arena: Allocator, source: [:0]const u8) ![]const Finding {
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, "src/x.zig", try Ast.parse(arena, source, .{}), &findings);
    return findings.items;
}

test "errdefer in a function that cannot return an error is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const findings = try found(arena,
        \\fn drop() void {
        \\    errdefer free();
        \\}
        \\fn find() ?*T {
        \\    const S = struct {
        \\        fn inner() !void {
        \\            errdefer free();
        \\        }
        \\    };
        \\    if (S.ok) {
        \\        errdefer free();
        \\    }
        \\}
        \\
    );
    try testing.expectEqual(2, findings.len);
    try testing.expectEqualStrings(
        "J017: src/x.zig:2: this errdefer never runs, because the function cannot return an error: " ++
            "move the fallible part into a function that returns an error union",
        try arena.print("{f}", .{findings[0]}),
    );
    try testing.expectEqual(11, findings[1].line);
}

test "errdefer in a function that can return an error is not reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const findings = try found(arena_state.allocator(),
        \\fn inferred() !void {
        \\    errdefer free();
        \\}
        \\fn explicit() Allocator.Error!*T {
        \\    errdefer free();
        \\}
        \\fn generic(comptime T: type) Result(T) {
        \\    errdefer free();
        \\}
        \\fn failure() error{Closed} {
        \\    errdefer free();
        \\}
        \\fn named() Allocator.Error {
        \\    errdefer free();
        \\}
        \\fn any() anyerror {
        \\    errdefer free();
        \\}
        \\test "x" {
        \\    errdefer free();
        \\}
        \\
    );
    try testing.expectEqual(0, findings.len);
}

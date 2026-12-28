//! Enforces `Locked(T)` (`src/base/locked.zig`) and scoped `defer guard.unlock(io)`
//! discipline outside tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "locks";

pub const Config = struct {
    root: []const u8,
    skip: []const []const u8 = &.{},
    baseline: []const Baseline.Count = &.{},
};

const code = "J012";

const void_baseline: Baseline = .{
    .code = code,
    .subject = "Locked(void)",
    .fix = "wrap protected state inside Locked(T), or justify external I/O serialization " ++
        "with '// lint-ignore: J012 -- <reason>'",
};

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
    const sources = try Source.all(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = ctx.config_path, .section = name, .key = "uses" };
    for (sources) |source| {
        if (isSkipped(config, source.path)) continue;
        if (try checkFile(arena, config, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(code, config.root, config.baseline, sources, findings);
}

fn isSkipped(config: Config, path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "_test.zig")) return true;
    for (config.skip) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
    }
    return false;
}

fn checkFile(
    arena: Allocator,
    config: Config,
    path: []const u8,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) !?usize {
    const full_path = try arena.print("{s}/{s}", .{ config.root, path });
    var tests: std.ArrayList(Span) = .empty;
    var defers: std.ArrayList(Span) = .empty;
    var guard_calls: std.ArrayList(Ast.Node.Index) = .empty;
    var locked_modules: std.ArrayList([]const u8) = .empty;
    var locked_aliases: std.ArrayList([]const u8) = .empty;
    const node_tags = ast.nodes.items(.tag);
    const token_tags = ast.tokens.items(.tag);
    for (node_tags, 0..) |tag, index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        switch (tag) {
            .test_decl => try tests.append(arena, .{
                .first = ast.firstToken(node),
                .last = ast.lastToken(node),
            }),
            .@"defer", .@"errdefer" => try defers.append(arena, .{
                .first = ast.firstToken(node),
                .last = ast.lastToken(node),
            }),
            .field_access => {
                const lhs, const field_tok = ast.nodeData(node).node_and_token;
                if (token_tags[field_tok] == .identifier and
                    std.mem.eql(u8, ast.tokenSlice(field_tok), "Guard"))
                {
                    try guard_calls.append(arena, lhs);
                }
            },
            else => {},
        }
        if (ast.fullVarDecl(node)) |var_decl| {
            try collectLockedAlias(arena, ast, token_tags, var_decl, &locked_modules, &locked_aliases);
        }
    }

    const justified = try justifiedLines(arena, ast);
    try checkBareTypes(arena, full_path, ast, tests.items, justified, findings);
    try checkLockDiscipline(arena, full_path, ast, tests.items, defers.items, justified, findings);
    var void_uses: std.ArrayList(Ast.TokenIndex) = .empty;
    try checkVoidLocks(
        arena,
        ast,
        tests.items,
        justified,
        guard_calls.items,
        locked_modules.items,
        locked_aliases.items,
        &void_uses,
    );
    return try void_baseline.check(arena, config.baseline, config.root, path, ast, void_uses.items, findings);
}

fn collectLockedAlias(
    arena: Allocator,
    ast: Ast,
    token_tags: []const std.zig.Token.Tag,
    var_decl: Ast.full.VarDecl,
    modules: *std.ArrayList([]const u8),
    aliases: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (token_tags[var_decl.ast.mut_token] != .keyword_const) return;
    const init_node = var_decl.ast.init_node.unwrap() orelse return;
    const name_tok = var_decl.ast.mut_token + 1;
    if (name_tok >= token_tags.len or token_tags[name_tok] != .identifier) return;
    const decl_name = ast.tokenSlice(name_tok);
    if (isLockedImport(ast, init_node)) {
        try modules.append(arena, decl_name);
        return;
    }
    if (isLockedExpr(ast, token_tags, init_node, modules.items, aliases.items)) {
        try aliases.append(arena, decl_name);
    }
}

fn isLockedImport(ast: Ast, node: Ast.Node.Index) bool {
    var call_buf: [2]Ast.Node.Index = undefined;
    const params = ast.builtinCallParams(&call_buf, node) orelse return false;
    if (!std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@import")) return false;
    if (params.len != 1) return false;
    const arg = params[0];
    if (ast.nodeTag(arg) != .string_literal) return false;
    const raw = ast.tokenSlice(ast.nodeMainToken(arg));
    return raw.len >= 2 and std.mem.endsWith(u8, raw[1 .. raw.len - 1], "locked.zig");
}

fn checkVoidLocks(
    arena: Allocator,
    ast: Ast,
    tests: []const Span,
    justified: []const usize,
    guard_calls: []const Ast.Node.Index,
    locked_modules: []const []const u8,
    locked_aliases: []const []const u8,
    uses: *std.ArrayList(Ast.TokenIndex),
) Allocator.Error!void {
    const token_tags = ast.tokens.items(.tag);
    for (ast.nodes.items(.tag), 0..) |_, index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        var call_buf: [1]Ast.Node.Index = undefined;
        const call = ast.fullCall(&call_buf, node) orelse continue;
        if (call.ast.params.len != 1) continue;
        if (!isLockedExpr(ast, token_tags, call.ast.fn_expr, locked_modules, locked_aliases)) continue;
        const param = unwrapGrouped(ast, call.ast.params[0]);
        if (ast.nodeTag(param) != .identifier) continue;
        const param_tok = ast.nodeMainToken(param);
        if (token_tags[param_tok] != .identifier or !std.mem.eql(u8, ast.tokenSlice(param_tok), "void")) continue;
        if (std.mem.findScalar(Ast.Node.Index, guard_calls, node) != null) continue;
        const first_tok = ast.firstToken(node);
        if (within(tests, first_tok)) continue;
        const line = ast.tokenLocation(0, first_tok).line + 1;
        if (isJustified(justified, line)) continue;
        try uses.append(arena, first_tok);
    }
}

fn unwrapGrouped(ast: Ast, node: Ast.Node.Index) Ast.Node.Index {
    var current = node;
    while (ast.nodeTag(current) == .grouped_expression) {
        current = ast.nodeData(current).node_and_token[0];
    }
    return current;
}

fn hasName(names: []const []const u8, target: []const u8) bool {
    for (names) |entry| if (std.mem.eql(u8, entry, target)) return true;
    return false;
}

fn isLockedExpr(
    ast: Ast,
    token_tags: []const std.zig.Token.Tag,
    node: Ast.Node.Index,
    locked_modules: []const []const u8,
    locked_aliases: []const []const u8,
) bool {
    return switch (ast.nodeTag(node)) {
        .identifier => blk: {
            const tok = ast.nodeMainToken(node);
            if (token_tags[tok] != .identifier) break :blk false;
            const ident = ast.tokenSlice(tok);
            break :blk std.mem.eql(u8, ident, "Locked") or hasName(locked_aliases, ident);
        },
        .field_access => blk: {
            const lhs, const field_tok = ast.nodeData(node).node_and_token;
            if (token_tags[field_tok] != .identifier or !std.mem.eql(u8, ast.tokenSlice(field_tok), "Locked")) {
                break :blk false;
            }
            if (isLockedImport(ast, lhs)) break :blk true;
            if (ast.nodeTag(lhs) != .identifier) break :blk false;
            const mod_tok = ast.nodeMainToken(lhs);
            break :blk token_tags[mod_tok] == .identifier and hasName(locked_modules, ast.tokenSlice(mod_tok));
        },
        else => false,
    };
}

fn checkBareTypes(
    arena: Allocator,
    path: []const u8,
    ast: Ast,
    tests: []const Span,
    justified: []const usize,
    findings: *std.ArrayList(Finding),
) Allocator.Error!void {
    const token_tags = ast.tokens.items(.tag);
    for (ast.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .field_access) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const lhs, const field_tok = ast.nodeData(node).node_and_token;
        if (within(tests, field_tok)) continue;
        const field = ast.tokenSlice(field_tok);
        if (!std.mem.eql(u8, field, "Mutex") and !std.mem.eql(u8, field, "Condition")) continue;
        if (!isIoExpr(ast, token_tags, lhs)) continue;
        const line = ast.tokenLocation(0, field_tok).line + 1;
        if (isJustified(justified, line)) continue;
        try findings.append(arena, .{
            .code = code,
            .path = path,
            .line = line,
            .message = "use Locked(T) from base/locked.zig instead of bare Io.Mutex or Io.Condition, " ++
                "or justify with '// lint-ignore: J012 -- <reason>'",
        });
    }
}

fn isIoExpr(ast: Ast, token_tags: []const std.zig.Token.Tag, node: Ast.Node.Index) bool {
    const tag = ast.nodeTag(node);
    if (tag == .identifier) {
        const tok = ast.nodeMainToken(node);
        return token_tags[tok] == .identifier and std.mem.eql(u8, ast.tokenSlice(tok), "Io");
    }
    if (tag == .field_access) {
        const lhs, const field_tok = ast.nodeData(node).node_and_token;
        if (token_tags[field_tok] != .identifier or !std.mem.eql(u8, ast.tokenSlice(field_tok), "Io")) return false;
        if (ast.nodeTag(lhs) != .identifier) return false;
        const root_tok = ast.nodeMainToken(lhs);
        return token_tags[root_tok] == .identifier and std.mem.eql(u8, ast.tokenSlice(root_tok), "std");
    }
    return false;
}

fn checkLockDiscipline(
    arena: Allocator,
    path: []const u8,
    ast: Ast,
    tests: []const Span,
    defers: []const Span,
    justified: []const usize,
    findings: *std.ArrayList(Finding),
) Allocator.Error!void {
    const node_tags = ast.nodes.items(.tag);
    for (node_tags, 0..) |tag, index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const first_tok = ast.firstToken(node);
        if (within(tests, first_tok)) continue;

        var block_buf: [2]Ast.Node.Index = undefined;
        if (ast.blockStatements(&block_buf, node)) |stmts| {
            try checkBlockStatements(arena, path, ast, stmts, justified, findings);
        }

        if (ast.fullIf(node)) |if_node| {
            try checkIfTryLock(arena, path, ast, if_node, justified, findings);
        }

        var call_buf: [1]Ast.Node.Index = undefined;
        if (ast.fullCall(&call_buf, node)) |call| {
            if (isMethodCall(ast, call, "unlock", 1) and !within(defers, first_tok)) {
                const line = ast.tokenLocation(0, first_tok).line + 1;
                if (!isJustified(justified, line)) {
                    try findings.append(arena, .{
                        .code = code,
                        .path = path,
                        .line = line,
                        .message = "release lock guards with 'defer <guard>.unlock(...)' in a scoped block " ++
                            "instead of manual unlock, or justify with '// lint-ignore: J012 -- <reason>'",
                    });
                }
            }
        }
        _ = tag;
    }
}

fn checkBlockStatements(
    arena: Allocator,
    path: []const u8,
    ast: Ast,
    stmts: []const Ast.Node.Index,
    justified: []const usize,
    findings: *std.ArrayList(Finding),
) Allocator.Error!void {
    for (stmts, 0..) |stmt, i| {
        const decl = ast.fullVarDecl(stmt) orelse continue;
        const init_node = decl.ast.init_node.unwrap() orelse continue;
        if (!isLockAcquisition(ast, init_node)) continue;
        const name_tok = decl.ast.mut_token + 1;
        if (ast.tokens.items(.tag)[name_tok] != .identifier) continue;
        const guard_name = ast.tokenSlice(name_tok);
        if (i + 1 < stmts.len and isDeferUnlockOf(ast, stmts[i + 1], guard_name)) continue;
        const line = ast.tokenLocation(0, decl.ast.mut_token).line + 1;
        if (isJustified(justified, line)) continue;
        try findings.append(arena, .{
            .code = code,
            .path = path,
            .line = line,
            .message = "pair lock acquisition with immediate 'defer <guard>.unlock(...)' in a scoped block, " ++
                "or justify with '// lint-ignore: J012 -- <reason>'",
        });
    }
}

fn checkIfTryLock(
    arena: Allocator,
    path: []const u8,
    ast: Ast,
    if_node: Ast.full.If,
    justified: []const usize,
    findings: *std.ArrayList(Finding),
) Allocator.Error!void {
    const payload_tok = if_node.payload_token orelse return;
    if (!isTryLockExpr(ast, if_node.ast.cond_expr)) return;
    const token_tags = ast.tokens.items(.tag);
    const name_tok = if (token_tags[payload_tok] == .asterisk) payload_tok + 1 else payload_tok;
    if (token_tags[name_tok] != .identifier) return;
    const guard_name = ast.tokenSlice(name_tok);

    var block_buf: [2]Ast.Node.Index = undefined;
    if (ast.blockStatements(&block_buf, if_node.ast.then_expr)) |stmts| {
        if (stmts.len > 0 and isDeferUnlockOf(ast, stmts[0], guard_name)) return;
    }
    const line = ast.tokenLocation(0, if_node.ast.if_token).line + 1;
    if (isJustified(justified, line)) return;
    try findings.append(arena, .{
        .code = code,
        .path = path,
        .line = line,
        .message = "pair tryLock() capture with immediate 'defer <guard>.unlock(...)' in a scoped block, " ++
            "or justify with '// lint-ignore: J012 -- <reason>'",
    });
}

fn isLockAcquisition(ast: Ast, node: Ast.Node.Index) bool {
    return switch (ast.nodeTag(node)) {
        .@"try" => isLockAcquisition(ast, ast.nodeData(node).node),
        .@"orelse", .@"catch" => isLockAcquisition(ast, ast.nodeData(node).node_and_node[0]),
        else => blk: {
            var call_buf: [1]Ast.Node.Index = undefined;
            const call = ast.fullCall(&call_buf, node) orelse break :blk false;
            break :blk isMethodCall(ast, call, "lock", 1) or
                isMethodCall(ast, call, "lockCancelable", 1) or
                isMethodCall(ast, call, "tryLock", 0);
        },
    };
}

fn isTryLockExpr(ast: Ast, node: Ast.Node.Index) bool {
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = ast.fullCall(&call_buf, node) orelse return false;
    return isMethodCall(ast, call, "tryLock", 0);
}

fn isMethodCall(ast: Ast, call: Ast.full.Call, method_name: []const u8, expected_args: usize) bool {
    if (call.ast.params.len != expected_args) return false;
    if (ast.nodeTag(call.ast.fn_expr) != .field_access) return false;
    _, const field_tok = ast.nodeData(call.ast.fn_expr).node_and_token;
    return std.mem.eql(u8, ast.tokenSlice(field_tok), method_name);
}

fn isDeferUnlockOf(ast: Ast, stmt: Ast.Node.Index, guard_name: []const u8) bool {
    if (ast.nodeTag(stmt) != .@"defer") return false;
    const expr = ast.nodeData(stmt).node;
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = ast.fullCall(&call_buf, expr) orelse return false;
    if (!isMethodCall(ast, call, "unlock", 1)) return false;
    const recv, _ = ast.nodeData(call.ast.fn_expr).node_and_token;
    if (ast.nodeTag(recv) != .identifier) return false;
    return std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(recv)), guard_name);
}

fn within(spans: []const Span, token: Ast.TokenIndex) bool {
    for (spans) |span| if (span.holds(token)) return true;
    return false;
}

fn isJustified(justified: []const usize, line: usize) bool {
    return hasLine(justified, line) or (line > 1 and hasLine(justified, line - 1));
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
            if (justifiesLock(comment)) try lines.append(arena, gap_number);
        }

        number += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        gap_start = start + ast.tokenSlice(@intCast(index)).len;
    }
    return lines.items;
}

/// Returns true when `comment` is a justified `// lint-ignore` directive
/// covering `J012`, such as `// lint-ignore: J012 -- RAII guard`.
pub fn justifiesLock(comment: []const u8) bool {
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

const test_config: Config = .{ .root = "src" };

fn findingsOfWith(arena: Allocator, config: Config, path: []const u8, source: [:0]const u8) ![]const Finding {
    const ast: Ast = try .parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, config, path, ast, &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.lessThan);
    return findings.items;
}

fn findingsOf(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const Finding {
    return findingsOfWith(arena, test_config, path, source);
}

test "bare Io.Mutex and Io.Condition outside tests fail, while tests and justified uses pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try findingsOf(arena, "core/x.zig",
        \\const std = @import("std");
        \\const Io = std.Io;
        \\
        \\const Bad = struct {
        \\    a: Io.Mutex = .init,
        \\    b: std.Io.Condition = .init,
        \\    // lint-ignore: J012 -- justified bare mutex
        \\    c: Io.Mutex = .init,
        \\};
        \\
        \\test "tests may use Io.Mutex directly" {
        \\    var m: Io.Mutex = .init;
        \\    var c: std.Io.Condition = .init;
        \\    _ = .{ &m, &c };
        \\}
        \\
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqual(5, found[0].line);
    try testing.expectEqual(6, found[1].line);
}

test "lock acquisitions require immediate defer guard.unlock and reject manual unlock" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try findingsOf(arena, "core/x.zig",
        \\fn good(x: anytype, io: anytype) !u32 {
        \\    const val = blk: {
        \\        const guard = x.lock(io);
        \\        defer guard.unlock(io);
        \\        break :blk guard.value.*;
        \\    };
        \\    {
        \\        const g2 = try x.lockCancelable(io);
        \\        defer g2.unlock(io);
        \\    }
        \\    {
        \\        const g3 = x.tryLock() orelse return val;
        \\        defer g3.unlock(io);
        \\    }
        \\    if (x.tryLock()) |g4| {
        \\        defer g4.unlock(io);
        \\    }
        \\    const opt_g = if (val > 0) x.lock(io) else null;
        \\    defer if (opt_g) |g| g.unlock(io);
        \\    return val;
        \\}
        \\
        \\fn bad(x: anytype, io: anytype) !void {
        \\    const g1 = x.lock(io);
        \\    g1.value.* = 1;
        \\    g1.unlock(io);
        \\
        \\    const g2 = try x.lockCancelable(io);
        \\    _ = g2;
        \\
        \\    if (x.tryLock()) |g3| {
        \\        g3.value.* = 2;
        \\        g3.unlock(io);
        \\    }
        \\}
        \\
        \\fn raii(x: anytype, io: anytype) !void {
        \\    // lint-ignore: J012 -- RAII wrapper transfers ownership
        \\    const g = x.lock(io);
        \\    errdefer g.unlock(io);
        \\    // lint-ignore: J012 -- RAII release
        \\    g.unlock(io);
        \\}
        \\
        \\fn fileLock(f: anytype, io: anytype) !void {
        \\    try f.lock(io, .exclusive);
        \\}
        \\
    );
    try testing.expectEqual(5, found.len);
    try testing.expectEqual(24, found[0].line);
    try testing.expectEqual(26, found[1].line);
    try testing.expectEqual(28, found[2].line);
    try testing.expectEqual(31, found[3].line);
    try testing.expectEqual(33, found[4].line);
}

test "unjustified Locked(void) outside tests fails unless justified or within baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source: [:0]const u8 =
        \\const locked = @import("../base/locked.zig");
        \\const Locked = locked.Locked;
        \\const L = Locked;
        \\const Other = struct {
        \\    fn Locked(comptime T: type) type { return T; }
        \\};
        \\const S = struct {
        \\    a: Locked(void) = .init({}),
        \\    b: Locked((void)) = .init({}),
        \\    c: L(void) = .init({}),
        \\    d: locked.Locked(void) = .init({}),
        \\    e: Locked(void).Guard,
        \\    f: Other.Locked(void),
        \\    // lint-ignore: J012 -- serializes external writes
        \\    g: Locked(void) = .init({}),
        \\    h: Locked(u32) = .init(0),
        \\};
        \\
        \\test "tests may use Locked(void)" {
        \\    var m: Locked(void) = .init({});
        \\    _ = &m;
        \\}
        \\
    ;
    const found = try findingsOf(arena, "core/x.zig", source);
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(8, found[0].line);
    try testing.expect(std.mem.find(u8, found[0].message, "4 uses of Locked(void)") != null);

    const exact_cfg: Config = .{
        .root = "src",
        .baseline = &.{.{ .path = "core/x.zig", .uses = 4 }},
    };
    try testing.expectEqual(0, (try findingsOfWith(arena, exact_cfg, "core/x.zig", source)).len);

    const lower_cfg: Config = .{
        .root = "src",
        .baseline = &.{.{ .path = "core/x.zig", .uses = 5 }},
    };
    const lowered = try findingsOfWith(arena, lower_cfg, "core/x.zig", source);
    try testing.expectEqual(1, lowered.len);
    try testing.expect(std.mem.find(u8, lowered[0].message, "lower it in lint/config.zon") != null);
}

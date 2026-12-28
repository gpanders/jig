//! The number of uses that a check allows in each file. A file must match its
//! number, so that the baseline only goes down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

const Baseline = @This();

code: []const u8,
/// Names what is counted, in the plural.
subject: []const u8,
/// How to fix a use above the baseline.
fix: []const u8,

pub const Count = struct {
    path: []const u8,
    uses: u32,
};

/// Reports the file `path` in `root` when the number of `uses` is not the one in `counts`.
pub fn check(
    self: Baseline,
    arena: Allocator,
    counts: []const Count,
    root: []const u8,
    path: []const u8,
    ast: Ast,
    uses: []const Ast.TokenIndex,
    findings: *std.ArrayList(Finding),
) !?usize {
    const allowed = for (counts) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.uses;
    } else 0;
    if (uses.len == allowed) return null;
    try findings.append(arena, .{
        .code = self.code,
        .path = try arena.print("{s}/{s}", .{ root, path }),
        .line = if (uses.len > 0) ast.tokenLocation(0, uses[0]).line + 1 else 1,
        .message = try arena.print("{d} uses of {s}, the baseline allows {d}: {s}", .{
            uses.len,
            self.subject,
            allowed,
            if (uses.len > allowed) self.fix else "lower it in lint/config.zon",
        }),
    });
    return if (uses.len < allowed) uses.len else null;
}

pub const Table = struct {
    ctx: Context,
    path: []const u8,
    section: ?[]const u8 = null,
    key: []const u8,
    tree: ?Ast = null,

    pub fn missing(
        self: *Table,
        rule: []const u8,
        root: []const u8,
        counts: anytype,
        sources: []const Source,
        findings: *std.ArrayList(Finding),
    ) !void {
        const arena = self.ctx.arena;
        for (counts) |entry| {
            for (sources) |source| {
                if (std.mem.eql(u8, source.path, entry.path)) break;
            } else {
                try findings.append(arena, .{
                    .code = rule,
                    .path = self.path,
                    .line = 1,
                    .message = try arena.print("the baseline names {s}/{s}, which does not exist", .{
                        root, entry.path,
                    }),
                });
                try self.lower(entry.path, 0, findings);
            }
        }
    }

    pub fn lower(self: *Table, path: []const u8, count: usize, findings: *std.ArrayList(Finding)) !void {
        const arena = self.ctx.arena;
        if (self.tree == null) {
            const text = try std.Io.Dir.cwd().readFileAllocOptions(
                self.ctx.io,
                self.path,
                arena,
                .limited(16 << 20),
                .of(u8),
                0,
            );
            self.tree = try .parse(arena, text, .{ .mode = .zon });
        }
        const ast = self.tree orelse unreachable;
        if (ast.errors.len != 0) return error.InvalidBaseline;
        const root = ast.rootDecls()[0];
        const section = if (self.section) |name| try field(ast, root, name) else root;
        const baseline = try field(ast, section, "baseline");
        var buf: [2]Ast.Node.Index = undefined;
        const entries = ast.fullArrayInit(&buf, baseline) orelse return error.InvalidBaseline;
        var match: ?Ast.Node.Index = null;
        for (entries.ast.elements) |entry| {
            const literal = ast.getNodeSource(try field(ast, entry, "path"));
            if (literal[0] != '"') return;
            const file = try std.zig.string_literal.parseAlloc(arena, literal);
            if (!std.mem.eql(u8, file, path)) continue;
            if (match != null) return;
            match = entry;
        }
        const entry = match orelse return;
        const value = try field(ast, entry, self.key);
        const old = try std.fmt.parseInt(u32, ast.getNodeSource(value), 0);
        if (count != 0 and count >= old) return;
        const node = if (count == 0) entry else value;
        var start = ast.tokenStart(ast.firstToken(node));
        var end: u32 = start + @as(u32, @intCast(ast.getNodeSource(node).len));
        if (count == 0) {
            const next = ast.lastToken(node) + 1;
            if (ast.tokenTag(next) == .comma) end = ast.tokenStart(next) + 1;
            while (start > 0 and ast.source[start - 1] == ' ') start -= 1;
            if (ast.source[end] == '\n') end += 1;
        }
        const edits = try arena.alloc(Finding.Fix, 1);
        edits[0] = .{
            .start = start,
            .end = end,
            .replacement = if (count == 0) "" else try arena.print("{d}", .{count}),
        };
        const finding = &findings.items[findings.items.len - 1];
        finding.fix_path = self.path;
        finding.original = ast.source;
        finding.fixes = edits;
    }
};

fn field(ast: Ast, node: Ast.Node.Index, name: []const u8) !Ast.Node.Index {
    var buf: [2]Ast.Node.Index = undefined;
    const fields = ast.fullStructInit(&buf, node) orelse return error.InvalidBaseline;
    for (fields.ast.fields) |value| {
        if (std.mem.eql(u8, ast.tokenSlice(ast.firstToken(value) - 2), name)) return value;
    }
    return error.InvalidBaseline;
}

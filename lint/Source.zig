const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Source = @This();

path: []const u8,
ast: Ast,

pub fn all(arena: Allocator, io: Io, root: []const u8) ![]const Source {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    var sources: std.ArrayList(Source) = .empty;
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, "node_modules")) try walker.enter(io, entry),
            .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                const path = try arena.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, path, Io.Dir.path.sep, '/');
                const text = try dir.readFileAllocOptions(io, path, arena, .limited(16 << 20), .of(u8), 0);
                try sources.append(arena, .{ .path = path, .ast = try Ast.parse(arena, text, .{}) });
            },
            else => {},
        }
    }

    return sources.items;
}

/// Parsed sources by root directory, so that checkers share one parse.
pub const Cache = struct {
    roots: std.array_hash_map.String([]const Source),

    pub const empty: Cache = .{ .roots = .empty };

    /// Returns the Zig files under `root`, parsed on the first call for `root`.
    pub fn get(cache: *Cache, arena: Allocator, io: Io, root: []const u8) ![]const Source {
        if (cache.roots.get(root)) |sources| return sources;
        const sources = try all(arena, io, root);
        try cache.roots.put(arena, root, sources);
        return sources;
    }
};

pub const Span = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
};

/// The tokens of each test declaration in `ast`.
pub fn testSpans(arena: Allocator, ast: Ast) ![]const Span {
    return spansOf(arena, ast, .test_decl);
}

/// The tokens of each node in `ast` that has the tag `tag`.
pub fn spansOf(arena: Allocator, ast: Ast, tag: Ast.Node.Tag) ![]const Span {
    var spans: std.ArrayList(Span) = .empty;
    for (ast.nodes.items(.tag), 0..) |found, index| {
        if (found != tag) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        try spans.append(arena, .{ .first = ast.firstToken(node), .last = ast.lastToken(node) });
    }

    return spans.items;
}

pub fn within(spans: []const Span, token: Ast.TokenIndex) bool {
    for (spans) |span| {
        if (span.first <= token and token <= span.last) return true;
    }

    return false;
}

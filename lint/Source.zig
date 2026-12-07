const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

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
                std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
                const text = try dir.readFileAllocOptions(io, path, arena, .limited(16 << 20), .of(u8), 0);
                try sources.append(arena, .{ .path = path, .ast = try Ast.parse(arena, text, .{}) });
            },
            else => {},
        }
    }

    return sources.items;
}

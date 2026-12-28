const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const ziglint = @import("ziglint");

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");

pub const name = "ziglint";
pub const Config = struct {};

pub fn check(ctx: Context, _: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    var files: std.ArrayList(ziglint.File) = .empty;
    for ([_][]const u8{ "build.zig", "bench.zig", "eval.zig" }) |path| try files.append(arena, .{ .path = path });
    for ([_][]const u8{ "src", "bench", "eval", "lint", "test" }) |root| {
        var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, "node_modules")) try walker.enter(io, entry),
            .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                try files.append(arena, .{ .path = try Io.Dir.path.join(arena, &.{ root, entry.path }) });
            },
            else => {},
        };
    }
    const diagnostics = try ziglint.lint(ctx.gpa, arena, io, files.items, .{
        .rules = rules,
        .zig_lib_path = ctx.zig_lib_path,
        .environ_map = ctx.environ_map,
    });
    for (diagnostics) |d| try findings.append(arena, try finding(arena, d));
}

fn finding(arena: Allocator, d: ziglint.Diagnostic) !Finding {
    const edits = try arena.alloc(Finding.Fix, d.fixes.len);
    for (edits, d.fixes) |*edit, fix| edit.* = .{
        .start = fix.start,
        .end = fix.end,
        .replacement = fix.replacement,
    };
    return .{
        .fixes = edits,
        .code = @tagName(d.rule),
        .path = d.path,
        .line = d.line,
        .column = d.column,
        .message = d.message,
    };
}

const rules: ziglint.Rule.Config = .{ .Z017 = .{ .enabled = false } };

test "lint follows imports, respects ignores and disables Z017" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data =
        \\pub const Thing = struct {
        \\    /// Deprecated: use new.
        \\    pub fn old(_: Thing) !void {}
        \\};
        \\
    });
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const file = try Io.Dir.path.join(arena, &.{ path, "main.zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data =
        \\const Thing = @import("dep.zig").Thing;
        \\
        \\const thing: Thing = .{};
        \\pub fn f() !void {
        \\    try thing.old(); // ziglint-ignore: Z011 -- test suppression
        \\    return try thing.old();
        \\}
        \\
    });
    const unused = try Io.Dir.path.join(arena, &.{ path, "unused.zig" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "unused.zig",
        .data = "const std = @import(\"std\");\n\npub const value=1;\n",
    });
    const files = [_]ziglint.File{ .{ .path = unused }, .{ .path = file } };
    const found = try ziglint.lint(std.testing.allocator, arena, io, &files, .{ .rules = rules });
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqual(ziglint.Rule.Z013, found[0].rule);
    try std.testing.expectEqual(ziglint.Rule.Z011, found[1].rule);
    try std.testing.expectEqual(6, found[1].line);
    const unused_import = try finding(arena, found[0]);
    try std.testing.expectEqualStrings("Z013", unused_import.code);
    try std.testing.expectEqual(1, unused_import.fixes.len);
}

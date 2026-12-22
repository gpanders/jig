const std = @import("std");
const Session = @import("Session.zig");
const Friction = @import("docs/Friction.zig");
const check = @import("docs/check.zig");
const Io = std.Io;

pub const name = "docs";
pub const summary = "Measure how well agents build on jig from its documentation";

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const command = if (args.len > 0) args[0] else "";
    if (std.mem.eql(u8, command, "report") and args.len == 2) {
        var buffer: [4096]u8 = undefined;
        var output = Io.File.stdout().writerStreaming(init.io, &buffer);
        try report(init.arena.allocator(), init.io, args[1], &output.interface);
        return output.interface.flush();
    }
    try Io.File.stdout().writeStreamingAll(init.io, "Usage: eval docs report DIRECTORY\n");
    if (command.len > 0) return error.UnknownCommand;
}

fn report(arena: std.mem.Allocator, io: Io, path: []const u8, out: *Io.Writer) !void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !Session.isJournal(entry.path)) continue;
        try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    if (paths.items.len == 0) return error.NoJournal;
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (paths.items) |journal| {
        const session = try Session.load(arena, io, try Io.Dir.path.join(arena, &.{ path, journal }));
        try out.print("{f}\n", .{std.json.fmt(.{
            .journal = journal,
            .friction = Friction.count(&session),
            .turns = session.turns.len,
        }, .{})});
    }
}

test {
    _ = Friction;
    _ = check;
}

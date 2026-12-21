const std = @import("std");
const Session = @import("ergonomics/Session.zig");
const Episode = @import("ergonomics/Episode.zig");
const Report = @import("ergonomics/Report.zig");
const trials = @import("ergonomics/trials.zig");
const fixture = @import("ergonomics/fixture.zig");
const analysis = @import("ergonomics/analysis.zig");
const failures = @import("ergonomics/failures.zig");
const sequences = @import("ergonomics/sequences.zig");
const activity = @import("ergonomics/activity.zig");
const detectors = .{ failures, sequences, activity };

pub const name = "ergonomics";
pub const summary = "Measure tool use and recovery in jig journals";

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const command = if (args.len > 0) args[0] else "";
    const rest = if (args.len > 0) args[1..] else args;
    if (std.mem.eql(u8, command, "analyze")) return analysis.analyze(init, rest, detect);
    if (std.mem.eql(u8, command, "fixture")) return fixture.serve(init.io);
    if (std.mem.eql(u8, command, "trial")) {
        var buffer: [4096]u8 = undefined;
        var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        try trials.run(init, rest, &output.interface, detect);
        return output.interface.flush();
    }
    try std.Io.File.stdout().writeStreamingAll(init.io,
        \\Usage: eval ergonomics analyze [OPTIONS] JOURNAL_OR_DIRECTORY...
        \\       eval ergonomics trial --case=CASE --model=MODEL --trials=N --budget=USD [--providers=FILE] JIG [JIG]
        \\See eval/ergonomics/README.md for options and examples.
        \\
    );
    if (command.len > 0) return error.UnknownCommand;
}

fn detect(arena: std.mem.Allocator, session: Session) ![]const Episode {
    var list: Episode.List = .empty;
    inline for (detectors) |detector| try detector.detect(arena, session, &list);
    return list.items;
}

test "ergonomics modules" {
    _ = Session;
    _ = Report;
    _ = trials;
    _ = fixture;
    inline for (detectors) |detector| _ = detector;
}

test "an edit retry after a read retains missing token coverage" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const turn: Session.Turn = .{ .model = "m", .id = 0, .time = 0, .count = 1 };
    const input: Session.Args = .{ .path = "a" };
    const session: Session = .{ .turns = &.{ turn, turn, turn }, .calls = &.{
        .{ .turn = 0, .name = "edit", .id = "a", .input = input, .failed = true, .text = "edit 1: old was not found" },
        .{ .turn = 1, .name = "read", .id = "b", .input = input, .failed = false },
        .{ .turn = 2, .name = "edit", .id = "c", .input = input, .failed = false },
    } };
    const episodes = try detect(memory.allocator(), session);
    for (episodes) |item| {
        if (item.kind != .recovery) continue;
        try std.testing.expectEqual(.after_read, item.outcome);
        try std.testing.expectEqual(2, item.distance.?);
        try std.testing.expect(item.tokens == null);
        return;
    }
    return error.MissingRecovery;
}

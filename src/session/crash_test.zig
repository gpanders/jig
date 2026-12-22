//! Session files after a simulated power loss.

const std = @import("std");
const testing = std.testing;

const mar = @import("marionette");

const Journal = @import("Journal.zig");

const id = "20260102T030405-0123abcd";
const agent_path = id ++ "/agents/1" ++ Journal.extension;
const prompts = [_][]const u8{ "one", "two", "three", "four" };

const Start = enum { create, deferred, agent };

const Outcome = struct {
    /// Records written before the power loss.
    written: usize,
    /// Whether every write finished before `ops` disk operations.
    finished: bool,
};

/// Writes a journal, loses power after `ops` disk operations, and checks
/// the journal that is left.
fn crashWhileWriting(start: Start, seed: u64, ops: u64) !Outcome {
    var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
    const io = sim.env.io();
    try std.Io.Dir.cwd().createDirPath(io, "sessions");
    try sim.env.disk.syncDir(.{ .path = "." });

    try sim.control.disk.setFaults(.{
        .crash_lost_write_rate = .percent(50),
        .crash_torn_write_rate = .percent(50),
        .crash_reordered_write_rate = .percent(50),
        .crash_lost_metadata_rate = .percent(50),
    });
    try sim.control.disk.crashAfterOps(ops);

    var written: usize = 0;
    var created = false;
    if (std.Io.Dir.cwd().openDir(io, "sessions", .{})) |dir| {
        var journal: Journal = undefined;
        const started = switch (start) {
            .create => journal.create(io, dir, id, "/work"),
            .deferred => journal.createDeferred(testing.allocator, io, dir, id, "/work"),
            .agent => journal.createAgent(io, dir, id, 1, "/work", .{}),
        };
        if (started) |_| {
            created = start != .deferred;
            for (prompts) |prompt| {
                _ = journal.user(.{ .text = prompt }, 0) catch break;
                written += 1;
                created = true;
            }
            if (!journal.hasFile()) journal.close();
        } else |_| {}
    } else |_| {}
    const finished = try sim.control.disk.disarmCrash();
    if (finished) try sim.control.disk.crash();
    try sim.control.disk.restart();
    try sim.control.process.restart(0);

    const dir = try std.Io.Dir.cwd().openDir(io, "sessions", .{});
    defer dir.close(io);
    var again: Journal = undefined;
    const opened = switch (start) {
        .create, .deferred => again.open(testing.allocator, io, dir, id, null),
        .agent => again.openAgent(testing.allocator, io, dir, id, 1, null),
    };
    const loaded = opened catch |err| {
        if (!created) return .{ .written = 0, .finished = finished };
        std.debug.print("{t}, seed {d}, crash after {d} ops: open failed: {t}\n", .{ start, seed, ops, err });
        return err;
    };
    defer loaded.deinit(testing.allocator);
    const messages = loaded.history.items(.message);
    testing.expect(messages.len >= written) catch |err| {
        std.debug.print("{t}, seed {d}, crash after {d} ops: kept {d} of {d} records\n", .{
            start, seed, ops, messages.len, written,
        });
        return err;
    };
    for (messages, 0..) |message, i| try testing.expectEqualStrings(prompts[i], message.user.text);
    _ = try again.user(.{ .text = "after" }, 0);
    again.close();

    const path = if (start == .agent) agent_path else id ++ Journal.extension;
    const text = try dir.readFileAlloc(io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    const reread = try Journal.parse(testing.allocator, text);
    defer reread.deinit(testing.allocator);
    try testing.expectEqual(text.len, reread.valid_len);
    try testing.expectEqual(messages.len + 1, reread.history.len);
    return .{ .written = written, .finished = finished };
}

/// Loses power after each disk operation in turn until the writes finish first.
fn expectSurvives(start: Start) !void {
    for (0..4) |seed| {
        var ops: u64 = 0;
        while (true) : (ops += 1) {
            try testing.expect(ops < 1000);
            const outcome = try crashWhileWriting(start, seed, ops);
            if (!outcome.finished) continue;
            try testing.expectEqual(prompts.len, outcome.written);
            break;
        }
    }
}

test "a session opens after a power loss and keeps every record that was written" {
    try expectSurvives(.create);
}

test "a session created with its first record survives a power loss" {
    try expectSurvives(.deferred);
}

test "a child agent's file survives a power loss" {
    try expectSurvives(.agent);
}

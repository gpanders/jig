//! Session files after a simulated power loss.

const std = @import("std");
const testing = std.testing;

const mar = @import("marionette");

const Journal = @import("Journal.zig");

const id = "20260102T030405-0123abcd";
const agent_path = id ++ "/agents/1" ++ Journal.extension;
const prompts = [_][]const u8{ "one", "two", "three", "four" };

const Start = enum { create, deferred, agent };

const ResultFormat = enum { parts, shared };

const Outcome = struct {
    /// Records written before the power loss.
    written: usize,
    /// Whether every write finished before `ops` disk operations.
    finished: bool,
};

/// Writes a journal, loses power after `ops` disk operations, and checks
/// the journal that is left.
fn crashWhileWriting(
    start: Start,
    format: ResultFormat,
    seed: u64,
    ops: u64,
    call: usize,
    end: usize,
) !Outcome {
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
            for (prompts[0..end], 0..) |prompt, i| {
                _ = if (i == call)
                    journal.assistant("fake", .{ .text = prompt, .tool_calls = &.{.{
                        .id = "c1",
                        .name = "read",
                        .args_json = "{}",
                    }} }, &.{}, 0) catch break
                else if (i == call + 1 and format == .shared)
                    journal.toolResultRecord(&.{
                        .call_id = "c1",
                        .is_error = false,
                        .result = .{ .content = .{ .text = prompt } },
                        .time = 0,
                    }) catch break
                else if (i == call + 1)
                    journal.toolResult("c1", false, .{}, &.{.{ .bundle = .{ .entries = &.{.{
                        .mime = "text/plain",
                        .value = .{ .text = prompt },
                    }} } }}, 0) catch break
                else
                    journal.user(.{ .text = prompt }, 0) catch break;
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
    try testing.expect(messages.len <= end + @intFromBool(end == call + 1));
    for (messages, 0..) |message, i| {
        if (i == call) {
            try testing.expectEqualStrings(prompts[i], message.assistant.text);
            try testing.expectEqualStrings("c1", message.assistant.tool_calls[0].id);
            try testing.expect(messages.len > i + 1);
        } else if (i == call + 1) {
            try testing.expectEqualStrings("c1", message.tool_result.call_id);
            const repaired = "result unknown: the core stopped";
            if (i >= written and std.mem.eql(u8, message.tool_result.text, repaired)) continue;
            try testing.expectEqualStrings(prompts[i], message.tool_result.text);
        } else {
            try testing.expectEqualStrings(prompts[i], message.user.text);
        }
    }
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
fn expectSurvives(start: Start, format: ResultFormat, call: usize) !void {
    for (0..4) |seed| {
        var ops: u64 = 0;
        while (true) : (ops += 1) {
            try testing.expect(ops < 1000);
            const outcome = try crashWhileWriting(start, format, seed, ops, call, prompts.len);
            if (!outcome.finished) continue;
            try testing.expectEqual(prompts.len, outcome.written);
            break;
        }
    }
}

test "a session opens after a power loss and keeps every record that was written" {
    try expectSurvives(.create, .parts, prompts.len);
}

test "a session created with its first record survives a power loss" {
    try expectSurvives(.deferred, .parts, prompts.len);
}

test "a child agent's file survives a power loss" {
    try expectSurvives(.agent, .parts, prompts.len);
}

test "a session survives a power loss while its file version changes" {
    for (std.enums.values(Start)) |start| try expectSurvives(start, .shared, 1);
}

test "a version change that was written but not synced survives a power loss with the next record" {
    for (0..16) |seed| {
        var ops: u64 = 0;
        while (true) : (ops += 1) {
            try testing.expect(ops < 1000);
            var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed });
            defer world.deinit();
            const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
            const io = sim.env.io();
            try std.Io.Dir.cwd().createDirPath(io, "sessions");
            try sim.env.disk.syncDir(.{ .path = "." });
            const dir = try std.Io.Dir.cwd().openDir(io, "sessions", .{});
            var journal: Journal = undefined;
            try journal.create(io, dir, id, "/work");
            {
                const file = try dir.openFile(io, id ++ ".jsonl", .{ .mode = .read_write });
                defer file.close(io);
                try file.writePositionalAll(io, "2", "{\"type\":\"session\",\"version\":".len);
            }
            try sim.control.disk.setFaults(.{
                .crash_lost_write_rate = .percent(50),
                .crash_reordered_write_rate = .percent(50),
            });
            try sim.control.disk.crashAfterOps(ops);
            const result: Journal.ToolResultInput = .{ .call_id = "c1", .is_error = false, .result = .{}, .time = 0 };
            const written = if (journal.toolResultRecord(&result)) |_| true else |_| false;
            const finished = try sim.control.disk.disarmCrash();
            if (finished) try sim.control.disk.crash();
            try sim.control.disk.restart();
            try sim.control.process.restart(0);

            const after = try std.Io.Dir.cwd().openDir(io, "sessions", .{});
            defer after.close(io);
            const text = try after.readFileAlloc(io, id ++ ".jsonl", testing.allocator, .unlimited);
            defer testing.allocator.free(text);
            const kept = std.mem.find(u8, text, "tool_result") != null;
            if (written) try testing.expect(kept);
            if (kept) {
                try testing.expect(std.mem.find(u8, text, "\"version\":2,") != null);
            }
            if (finished) break;
        }
    }
}

test "fuzz journal recovery after mixed writes" {
    const choices = @import("../testing.zig").fuzzChoices;
    try testing.fuzz({}, fuzzRecovery, .{ .corpus = &.{
        choices(&.{ @backingInt(Start.create), @backingInt(ResultFormat.parts), 1, 100, 1, 2 }),
        choices(&.{ @backingInt(Start.deferred), @backingInt(ResultFormat.shared), 2, 100, 1, 0 }),
        choices(&.{ @backingInt(Start.agent), @backingInt(ResultFormat.shared), 3, 15, 0, 2 }),
    } });
}

fn fuzzRecovery(_: void, smith: *testing.Smith) !void {
    const start = smith.value(Start);
    const format = smith.value(ResultFormat);
    const seed = smith.value(u64);
    const ops = smith.valueRangeAtMost(u64, 0, 100);
    const call = smith.index(prompts.len - 1);
    const end = call + 1 + smith.index(prompts.len - call);
    _ = try crashWhileWriting(start, format, seed, ops, call, end);
}

test "a chosen transcription model survives a power loss once it is written" {
    for (0..4) |seed| {
        var ops: u64 = 0;
        while (true) : (ops += 1) {
            try testing.expect(ops < 1000);
            var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed });
            defer world.deinit();
            const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
            const io = sim.env.io();
            try std.Io.Dir.cwd().createDirPath(io, "sessions");
            try sim.env.disk.syncDir(.{ .path = "." });
            const dir = try std.Io.Dir.cwd().openDir(io, "sessions", .{});
            var journal: Journal = undefined;
            try journal.create(io, dir, id, "/work");
            try journal.setTranscriptionModel("a/first");
            try sim.control.disk.setFaults(.{
                .crash_lost_write_rate = .percent(50),
                .crash_torn_write_rate = .percent(50),
            });
            try sim.control.disk.crashAfterOps(ops);
            const written = if (journal.setTranscriptionModel("a/second")) |_| true else |_| false;
            const finished = try sim.control.disk.disarmCrash();
            if (finished) try sim.control.disk.crash();
            try sim.control.disk.restart();
            try sim.control.process.restart(0);

            const after = try std.Io.Dir.cwd().openDir(io, "sessions", .{});
            defer after.close(io);
            var again: Journal = undefined;
            const loaded = try again.open(testing.allocator, io, after, id, null);
            defer loaded.deinit(testing.allocator);
            defer again.close();
            const name = loaded.transcription_model.?;
            if (written or !std.mem.eql(u8, name, "a/first")) try testing.expectEqualStrings("a/second", name);
            if (finished) break;
        }
    }
}

test "a session keeps its records when power is lost while it is compressed or restored" {
    const Step = enum { compress, compress_open, restore, restore_open };
    for (std.enums.values(Step)) |step| for (0..4) |seed| {
        var ops: u64 = 0;
        while (true) : (ops += 1) {
            try testing.expect(ops < 1000);
            var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed });
            defer world.deinit();
            const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
            const io = sim.env.io();
            try std.Io.Dir.cwd().createDirPath(io, "sessions");
            try sim.env.disk.syncDir(.{ .path = "." });
            const dir = try std.Io.Dir.cwd().openDir(io, "sessions", .{ .iterate = true });
            var journal: Journal = undefined;
            try journal.create(io, dir, id, "/work");
            for (prompts) |prompt| _ = try journal.user(.{ .text = prompt }, 0);
            const path = id ++ Journal.extension;
            if (step == .restore_open) {
                try testing.expect(try journal.compressInPlace(testing.allocator, dir, path));
            } else if (step != .compress_open) {
                journal.close();
                if (step == .restore) try Journal.compressSession(testing.allocator, io, dir, id);
            }

            try sim.control.disk.setFaults(.{
                .crash_lost_write_rate = .percent(50),
                .crash_torn_write_rate = .percent(50),
                .crash_reordered_write_rate = .percent(50),
                .crash_lost_metadata_rate = .percent(50),
            });
            try sim.control.disk.crashAfterOps(ops);
            switch (step) {
                .compress => if (Journal.compressSession(testing.allocator, io, dir, id)) |_| {} else |_| {},
                .compress_open => {
                    _ = journal.compressInPlace(testing.allocator, dir, path) catch false;
                    journal.close();
                },
                .restore => if (journal.open(testing.allocator, io, dir, id, null)) |loaded| {
                    loaded.deinit(testing.allocator);
                    journal.close();
                } else |_| {},
                .restore_open => {
                    _ = journal.user(.{ .text = "last" }, 0) catch 0;
                    journal.close();
                },
            }
            const finished = try sim.control.disk.disarmCrash();
            if (finished) try sim.control.disk.crash();
            try sim.control.disk.restart();
            try sim.control.process.restart(0);

            const after = try std.Io.Dir.cwd().openDir(io, "sessions", .{ .iterate = true });
            defer after.close(io);
            var again: Journal = undefined;
            const loaded = again.open(testing.allocator, io, after, id, null) catch |err| {
                std.debug.print("{t}, seed {d}, crash after {d} ops: open failed: {t}\n", .{ step, seed, ops, err });
                return err;
            };
            defer loaded.deinit(testing.allocator);
            defer again.close();
            const messages = loaded.history.items(.message);
            try testing.expect(messages.len >= prompts.len);
            for (prompts, messages[0..prompts.len]) |prompt, message| {
                try testing.expectEqualStrings(prompt, message.user.text);
            }
            if (finished) break;
        }
    };
}

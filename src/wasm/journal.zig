//! Writes a session journal on a simulated disk, loses power after a chosen
//! number of disk operations, restarts, and opens the journal again, so a
//! page can show how a session survives a crash.
//!
//! `crash` writes JSON to the output buffer: the prompts written before the
//! crash, the file as the restarted disk holds it, the prompts that the
//! journal kept, and the disk's trace.

const std = @import("std");
const gpa = std.heap.wasm_allocator;

const mar = @import("marionette");

const Journal = @import("../session/Journal.zig");

const id = "20260101T120000-5e55a1d0";
const prompts = [_][]const u8{ "one", "two", "three", "four" };

var output: std.ArrayList(u8) = .empty;

/// Returns the address of the output buffer.
export fn outputPtr() [*]const u8 {
    return output.items.ptr;
}

/// Runs the scenario with `seed` and a power loss after `ops` disk
/// operations, writes the result, and returns its length. Each fault of the
/// crash, such as a lost or torn write, happens with `percent` chance.
export fn crash(seed: u64, ops: u64, percent: u32) usize {
    output.clearRetainingCapacity();
    run(seed, ops, percent) catch |err| {
        output.clearRetainingCapacity();
        output.print(gpa, "{{\"error\":\"{t}\"}}", .{err}) catch @trap();
    };
    return output.items.len;
}

/// Returns the number of prompts that the scenario writes.
export fn promptCount() u32 {
    return prompts.len;
}

const Result = struct {
    /// Whether the journal file was created before the crash.
    created: bool,
    written: []const []const u8,
    finished: bool,
    file: ?[]const u8,
    kept: []const []const u8,
    damage: usize,
    open_error: ?[]const u8,
    trace: []const u8,
};

fn run(seed: u64, ops: u64, percent: u32) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var world: mar.World = try .init(gpa, .{ .seed = seed });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 16 } });
    const io = sim.env.io();
    try std.Io.Dir.cwd().createDirPath(io, "sessions");
    try sim.env.disk.syncDir(.{ .path = "." });
    const rate: mar.BuggifyRate = .percent(@intCast(@min(percent, 100)));
    try sim.control.disk.setFaults(.{
        .crash_lost_write_rate = rate,
        .crash_torn_write_rate = rate,
        .crash_reordered_write_rate = rate,
        .crash_lost_metadata_rate = rate,
    });
    try sim.control.disk.crashAfterOps(ops);

    var written: usize = 0;
    var created = false;
    if (std.Io.Dir.cwd().openDir(io, "sessions", .{})) |dir| {
        var journal: Journal = undefined;
        if (journal.create(io, dir, id, "/work")) |_| {
            created = true;
            for (prompts) |prompt| {
                _ = journal.user(.{ .text = prompt }, 0) catch break;
                written += 1;
            }

            if (!journal.hasFile()) journal.close();
        } else |_| {}
    } else |_| {}

    const finished = try sim.control.disk.disarmCrash();
    if (finished) try sim.control.disk.crash();
    try sim.control.disk.restart();
    try sim.control.process.restart(0);

    var result: Result = .{
        .created = created,
        .written = prompts[0..written],
        .finished = finished,
        .file = null,
        .kept = &.{},
        .damage = 0,
        .open_error = null,
        .trace = "",
    };

    const dir = std.Io.Dir.cwd().openDir(io, "sessions", .{}) catch |err| {
        result.open_error = @errorName(err);
        result.trace = world.traceBytes();
        return write(result);
    };
    defer dir.close(io);
    result.file = dir.readFileAlloc(io, id ++ Journal.extension, arena, .limited(1 << 16)) catch null;

    var damage: Journal.Damage = .{};
    var again: Journal = undefined;
    if (again.open(gpa, io, dir, id, &damage)) |loaded| {
        defer loaded.deinit(gpa);
        var kept: std.ArrayList([]const u8) = .empty;
        for (loaded.history.items(.message)) |message| {
            try kept.append(arena, try arena.dupe(u8, message.user.text));
        }

        result.kept = kept.items;
        again.close();
    } else |err| result.open_error = @errorName(err);
    result.damage = damage.line;
    result.trace = world.traceBytes();
    try write(result);
}

fn write(result: Result) !void {
    var out: std.Io.Writer.Allocating = .fromArrayList(gpa, &output);
    defer output = out.toArrayList();
    try std.json.Stringify.value(result, .{}, &out.writer);
}

//! Runs the benchmarks, the entry point of `zig build bench`. Each one prints a row: the CPU time of one iteration,
//! then what it allocated.
//!
//! `zig build bench` runs every benchmark. `--filter text` runs the ones whose
//! name holds `text`. `--name text` runs the one whose name is `text`.
//!
//! `--json` prints each row as one line of JSON. `--once` runs each benchmark
//! once, without timing, so that Cachegrind can count its instructions (see
//! `bench/harness.zig`). `--record REV` runs each benchmark under Cachegrind
//! and prints the counts for commit REV (see `bench/record.zig`).
//!
//! `--write-session STATE CWD MB` runs no benchmark. It writes a synthetic
//! session of about MB megabytes for the project in CWD, under the state
//! directory STATE (the value of `XDG_STATE_HOME` that jig then reads).

const std = @import("std");

const bench_harness = @import("bench/harness.zig");
const workloads = @import("bench/workloads.zig");
const replay = @import("bench/replay.zig");
const record = @import("bench/record.zig");
const session = @import("bench/session.zig");
const session_dirs = @import("src/session/dirs.zig");

const Entry = struct {
    name: []const u8,
    run: *const fn (*bench_harness.Harness) anyerror!bench_harness.Result,
};

const entries = [_]Entry{
    .{ .name = "journal.open 1 MB", .run = workloads.journalOpen1 },
    .{ .name = "journal.open 8 MB", .run = workloads.journalOpen8 },
    .{ .name = "journal.open 32 MB", .run = workloads.journalOpen32 },
    .{ .name = "journal.index 8 MB", .run = workloads.journalIndex8 },
    .{ .name = "wire.encode 100 kB", .run = workloads.wireEncode },
    .{ .name = "wire.decode 100 kB", .run = workloads.wireDecode },
    .{ .name = "markdown.parse 2000 lines", .run = workloads.markdownParse },
    .{ .name = "sse.chat_completions 43 kB", .run = workloads.sseChatCompletions },
    .{ .name = "sse.anthropic tools 1.6 kB", .run = workloads.sseAnthropic },
    .{ .name = "request.encode 30 messages", .run = workloads.requestEncode },
    .{ .name = "tools.definitions", .run = workloads.toolDefinitions },
    .{ .name = "prompt.render", .run = workloads.promptRender },
    .{ .name = "turn_start.no_hooks 50 tools", .run = workloads.turnStartNoHooks },
    .{ .name = "turn_start.1_hook 10 tools", .run = workloads.turnStartOneHook10 },
    .{ .name = "turn_start.1_hook 50 tools", .run = workloads.turnStartOneHook50 },
    .{ .name = "turn_start.5_hooks 50 tools", .run = workloads.turnStartFiveHooks50 },
    .{ .name = "replay.tui 40 MB", .run = replay.tui40 },
};

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;

    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    var filter: []const u8 = "";
    var name: ?[]const u8 = null;
    var json = false;
    var mode: bench_harness.Mode = .sample;
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--filter")) {
            index += 1;
            if (index == argv.len) return error.MissingFilter;
            filter = argv[index];
        } else if (std.mem.eql(u8, arg, "--name")) {
            index += 1;
            if (index == argv.len) return error.MissingName;
            name = argv[index];
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--once")) {
            mode = .once;
        } else if (std.mem.eql(u8, arg, "--record")) {
            index += 1;
            if (index == argv.len) return error.MissingRevision;
            var names: [entries.len][]const u8 = undefined;
            for (entries, &names) |entry, *name_slot| name_slot.* = entry.name;
            try record.record(arena, init.io, out, &names, argv[index]);
            return out.flush();
        } else if (std.mem.eql(u8, arg, "--write-session")) {
            if (index + 3 >= argv.len) return error.MissingArgument;
            const megabytes = try std.fmt.parseInt(usize, argv[index + 3], 10);
            const root = try std.Io.Dir.path.join(arena, &.{ argv[index + 1], "jig", "sessions" });
            var dir = try session_dirs.openDir(init.io, root, argv[index + 2]);
            defer dir.close(init.io);
            try session.write(init.gpa, init.io, dir, megabytes << 20);
            try out.print("wrote session {s}\n", .{session.id});
            return out.flush();
        } else {
            return error.UnknownArgument;
        }
    }

    var bench: bench_harness.Harness = .init(init.gpa, init.io, mode);
    if (!json) try bench_harness.printHeader(out);
    var ran = false;
    for (entries) |entry| {
        if (filter.len > 0 and std.mem.find(u8, entry.name, filter) == null) continue;
        if (name) |wanted| if (!std.mem.eql(u8, entry.name, wanted)) continue;
        const row: bench_harness.Row = .{ .name = entry.name, .result = try entry.run(&bench) };
        if (json) try bench_harness.printJson(out, row) else try bench_harness.printRow(out, row);
        try out.flush();
        ran = true;
    }

    if (name != null and !ran) return error.UnknownBenchmark;
}

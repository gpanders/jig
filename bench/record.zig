//! One commit's benchmark record, for the site's benchmarks page.
//!
//! `record` runs each benchmark in its own process under Cachegrind, in
//! `once` mode. It prints one line of JSON with the fields `commit`, `time`,
//! `subject` and `benchmarks`. Each benchmark has the fields `name`,
//! `instructions`, `allocations`, `frees`, `bytes` and `peak`.
//!
//! It reads the commit time and subject with `git`. Set `GIT_DIR` when the
//! working directory has no repository.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const counts_path = "zig-out/bench-cachegrind.out";

const Row = struct {
    name: []const u8,
    allocations: u64,
    frees: u64,
    bytes: u64,
    peak: u64,
};

const Benchmark = struct {
    name: []const u8,
    instructions: u64,
    allocations: u64,
    frees: u64,
    bytes: u64,
    peak: u64,
};

pub fn record(arena: Allocator, io: Io, writer: *Io.Writer, names: []const []const u8, revision: []const u8) !void {
    const log = try run(arena, io, &.{ "git", "log", "-1", "--format=%H%x00%cI%x00%s", revision });
    var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log, "\n"), 0);
    const commit = fields.next() orelse return error.BadGitLog;
    const time = fields.next() orelse return error.BadGitLog;
    const subject = fields.next() orelse return error.BadGitLog;

    const self = try std.process.executablePathAlloc(io, arena);
    const benchmarks = try arena.alloc(Benchmark, names.len);
    defer Io.Dir.cwd().deleteFile(io, counts_path) catch {};
    for (names, benchmarks) |name, *benchmark| {
        const output = try run(arena, io, &.{
            "valgrind",
            "--tool=cachegrind",
            "--instr-at-start=no",
            "--cache-sim=no",
            "--cachegrind-out-file=" ++ counts_path,
            "--quiet",
            self,
            "--once",
            "--json",
            "--name",
            name,
        });
        const row = try std.json.parseFromSliceLeaky(Row, arena, output, .{ .ignore_unknown_fields = true });
        const counts = try Io.Dir.cwd().readFileAlloc(io, counts_path, arena, .unlimited);
        benchmark.* = .{
            .name = row.name,
            .instructions = try instructions(counts),
            .allocations = row.allocations,
            .frees = row.frees,
            .bytes = row.bytes,
            .peak = row.peak,
        };
    }

    try std.json.Stringify.value(.{
        .commit = commit,
        .time = time,
        .subject = subject,
        .benchmarks = benchmarks,
    }, .{}, writer);
    try writer.writeByte('\n');
}

fn run(arena: Allocator, io: Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (!result.term.success()) {
        std.log.err("{s} failed: {s}", .{ argv[0], result.stderr });
        return error.CommandFailed;
    }

    return result.stdout;
}

/// Returns the instruction count from the `summary:` line of a Cachegrind output file.
fn instructions(counts: []const u8) !u64 {
    var lines = std.mem.splitScalar(u8, counts, '\n');
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, line, "summary:") orelse continue;
        return std.fmt.parseInt(u64, std.mem.trim(u8, value, " "), 10);
    }

    return error.NoSummary;
}

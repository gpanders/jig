//! Timing and allocation counts for the benchmarks in this directory.
//!
//! A benchmark is a function that takes a context and does one iteration of
//! the work. `measure` runs it enough times to see the cost, and then once
//! more alone to count what it allocated.
//!
//! Time is CPU time of the process, not wall time. CPU time leaves out the
//! time that other work kept the process off a CPU. Of the samples, the
//! fastest is reported, because other work disturbs it least.
//!
//! In `once` mode, the harness runs a benchmark one time to warm it up, then
//! one more time between Cachegrind's start and stop requests. Under
//! `valgrind --tool=cachegrind --instr-at-start=no`, Cachegrind counts only
//! the second run.

const std = @import("std");

const CountingAllocator = @import("../src/base/CountingAllocator.zig");

const cachegrind = std.valgrind.cachegrind;

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// How many samples of one benchmark the harness takes.
const sample_count = 7;
/// The shortest sample that calibration accepts, so that the clock's own cost
/// stays small.
const sample_ns = 20 * std.time.ns_per_ms;
/// The most iterations that calibration tries before it accepts a short sample.
const iteration_max = 1 << 12;

pub const Mode = enum { sample, once };

pub const Benchmark = struct {
    name: []const u8,
    run: *const fn (*Harness) anyerror!Result,
};

/// Benchmarks of one operation at different sizes or settings.
pub const Family = struct {
    name: []const u8,
    /// One or two plain sentences.
    description: []const u8,
    benchmarks: []const Benchmark,
};

pub const Result = struct {
    iterations: u64,
    /// CPU time of one iteration, in the fastest sample. Null in `once` mode.
    cpu_ns_min: ?u64,
    /// CPU time of one iteration, in the middle sample. Null in `once` mode.
    cpu_ns_median: ?u64,
    allocations: u64,
    frees: u64,
    bytes: u64,
    peak: u64,
};

pub const Harness = struct {
    io: Io,
    /// The allocator a benchmark gets. Its requests are counted.
    counting: CountingAllocator,
    /// For fixtures, so that their memory is not part of a measurement.
    setup: Allocator,
    mode: Mode,

    pub fn init(child: Allocator, io: Io, mode: Mode) Harness {
        return .{ .io = io, .counting = .init(child), .setup = child, .mode = mode };
    }

    pub fn allocator(self: *Harness) Allocator {
        return self.counting.allocator();
    }

    /// Runs `run` often enough to measure it, then once more alone for the
    /// allocation counts. `run` must free everything it allocates.
    pub fn measure(
        self: *Harness,
        ctx: anytype,
        comptime run: fn (@TypeOf(ctx)) anyerror!void,
    ) !Result {
        if (self.mode == .once) return self.measureOnce(ctx, run);

        var iterations: u64 = 1;
        var took = try self.time(ctx, run, iterations);
        while (took < sample_ns and iterations < iteration_max) {
            iterations *= 2;
            took = try self.time(ctx, run, iterations);
        }

        var durations: [sample_count]u64 = undefined;
        for (&durations) |*duration| duration.* = try self.time(ctx, run, iterations);
        const fastest = std.mem.min(u64, &durations);
        std.mem.sort(u64, &durations, {}, std.sort.asc(u64));

        self.counting.reset();
        try run(ctx);
        const counts = self.counting.counts();

        return .{
            .iterations = iterations,
            .cpu_ns_min = fastest / iterations,
            .cpu_ns_median = durations[sample_count / 2] / iterations,
            .allocations = counts.allocations,
            .frees = counts.frees,
            .bytes = counts.bytes,
            .peak = counts.peak,
        };
    }

    fn measureOnce(
        self: *Harness,
        ctx: anytype,
        comptime run: fn (@TypeOf(ctx)) anyerror!void,
    ) !Result {
        try run(ctx);
        self.counting.reset();
        cachegrind.startInstrumentation();
        const outcome = run(ctx);
        cachegrind.stopInstrumentation();
        try outcome;
        const counts = self.counting.counts();
        return .{
            .iterations = 1,
            .cpu_ns_min = null,
            .cpu_ns_median = null,
            .allocations = counts.allocations,
            .frees = counts.frees,
            .bytes = counts.bytes,
            .peak = counts.peak,
        };
    }

    fn time(
        self: *Harness,
        ctx: anytype,
        comptime run: fn (@TypeOf(ctx)) anyerror!void,
        iterations: u64,
    ) !u64 {
        const start = Io.Clock.cpu_process.now(self.io);
        for (0..iterations) |_| try run(ctx);
        const end = Io.Clock.cpu_process.now(self.io);
        return @intCast(start.durationTo(end).nanoseconds);
    }
};

/// The row of the table that one benchmark prints.
pub const Row = struct {
    name: []const u8,
    family: *const Family,
    result: Result,
};

pub fn printHeader(writer: *Io.Writer) !void {
    try writer.print("{s:<32} {s:>8} {s:>13} {s:>13} {s:>10} {s:>11} {s:>12} {s:>12}\n", .{
        "benchmark", "iters", "min us/op", "med us/op", "allocs", "frees", "bytes", "peak",
    });
}

/// Prints the family's name and description above its rows.
pub fn printFamily(writer: *Io.Writer, family: *const Family) !void {
    try writer.print("\n{s}: {s}\n", .{ family.name, family.description });
}

pub fn printRow(writer: *Io.Writer, row: Row) !void {
    const result = row.result;
    try writer.print("{s:<32} {d:>8}", .{ row.name, result.iterations });
    for ([_]?u64{ result.cpu_ns_min, result.cpu_ns_median }) |cpu_ns| {
        if (cpu_ns) |ns| {
            try writer.print(" {d:>13.2}", .{@as(f64, @floatFromInt(ns)) / 1000});
        } else {
            try writer.print(" {s:>13}", .{"-"});
        }
    }
    try writer.print(" {d:>10} {d:>11} {d:>12} {d:>12}", .{
        result.allocations,
        result.frees,
        result.bytes,
        result.peak,
    });
    if (result.allocations != result.frees) try writer.writeAll("  LEAK");
    try writer.writeByte('\n');
}

/// Prints `row` as one line of JSON. A null field is left out.
pub fn printJson(writer: *Io.Writer, row: Row) !void {
    const result = row.result;
    try std.json.Stringify.value(.{
        .name = row.name,
        .family = row.family.name,
        .description = row.family.description,
        .iterations = result.iterations,
        .cpu_ns_min = result.cpu_ns_min,
        .cpu_ns_median = result.cpu_ns_median,
        .allocations = result.allocations,
        .frees = result.frees,
        .bytes = result.bytes,
        .peak = result.peak,
    }, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('\n');
}

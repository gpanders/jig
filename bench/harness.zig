//! Timing and allocation counts for the benchmarks in this directory.
//!
//! A benchmark is a function that takes a context and does one iteration of
//! the work. `measure` runs it enough times to see the cost, and then once
//! more alone to count what it allocated.
//!
//! Time is CPU time of the process, not wall time. CPU time leaves out the
//! time that other work kept the process off a CPU. Of the samples, the
//! fastest is reported, because other work disturbs it least.

const std = @import("std");

const CountingAllocator = @import("../src/base/CountingAllocator.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// How many samples of one benchmark the harness takes.
const sample_count = 7;
/// The shortest sample that calibration accepts, so that the clock's own cost
/// stays small.
const sample_ns = 20 * std.time.ns_per_ms;
/// The most iterations that calibration tries before it accepts a short sample.
const iteration_max = 1 << 12;

pub const Result = struct {
    iterations: u64,
    /// CPU time of one iteration, in the fastest sample.
    cpu_ns_min: u64,
    /// CPU time of one iteration, in the middle sample.
    cpu_ns_median: u64,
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

    pub fn init(child: Allocator, io: Io) Harness {
        return .{ .io = io, .counting = .init(child), .setup = child };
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
    result: Result,
};

pub fn printHeader(writer: *Io.Writer) !void {
    try writer.print("{s:<32} {s:>8} {s:>13} {s:>13} {s:>10} {s:>11} {s:>12} {s:>12}\n", .{
        "benchmark", "iters", "min us/op", "med us/op", "allocs", "frees", "bytes", "peak",
    });
}

pub fn printRow(writer: *Io.Writer, row: Row) !void {
    const result = row.result;
    try writer.print("{s:<32} {d:>8} {d:>13.2} {d:>13.2}", .{
        row.name,
        result.iterations,
        @as(f64, @floatFromInt(result.cpu_ns_min)) / 1000,
        @as(f64, @floatFromInt(result.cpu_ns_median)) / 1000,
    });
    try writer.print(" {d:>10} {d:>11} {d:>12} {d:>12}", .{
        result.allocations,
        result.frees,
        result.bytes,
        result.peak,
    });
    if (result.allocations != result.frees) try writer.writeAll("  LEAK");
    try writer.writeByte('\n');
}

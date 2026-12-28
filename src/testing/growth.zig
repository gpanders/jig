//! Finds inputs that cost a parser far more than their length: repeated
//! short tokens whose memory or CPU time grows faster than the input.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const CountingAllocator = @import("../base/CountingAllocator.zig");

/// The length of the first input for each pattern. The second input is
/// `growth` times as long.
const len = 1 << 10;
const growth = 8;
/// Linear cost grows by `growth` and quadratic cost by its square.
const growth_max = 20;
/// A parse that allocates less than this for each byte of its input passes.
const bytes_max = 600;
/// The memory for one parse. A parse that needs more fails.
const memory_max = 64 << 20;
/// The number of measurements that a slow pattern gets, to rule out noise.
const attempts = 5;
/// The number of patterns to list.
const failures_max = 8;

const Shape = enum {
    /// ABABAB
    alternating,
    /// AAABBB
    nested,
};

/// Parses each pair of `tokens`, repeated in each shape. Fails and lists the
/// first patterns whose cost is not linear. ThreadSanitizer builds skip the test.
pub fn expectLinear(
    comptime parse: fn (Allocator, []const u8) anyerror!void,
    io: Io,
    tokens: []const []const u8,
) !void {
    if (builtin.sanitize_thread) return error.SkipZigTest;
    const gpa = std.heap.smp_allocator;
    const buffer = try gpa.alloc(u8, len * growth);
    defer gpa.free(buffer);
    const memory_buffer = try gpa.alloc(u8, memory_max);
    defer gpa.free(memory_buffer);

    var failures: usize = 0;
    for (tokens) |first| for (tokens) |second| for (std.enums.values(Shape)) |shape| {
        if (shape == .nested and std.mem.eql(u8, first, second)) continue;
        if (failures == failures_max) return error.CostIsNotLinear;
        var small: Cost = .{};
        var large: Cost = .{};
        const time, const memory = for (0..attempts) |_| {
            small.update(try measure(parse, io, memory_buffer, fill(buffer[0..len], first, second, shape)));
            large.update(try measure(parse, io, memory_buffer, fill(buffer, first, second, shape)));
            const time = large.ns / small.ns;
            const memory = if (large.bytes > bytes_max * buffer.len) large.bytes / small.bytes else 0;
            if (time < growth_max and memory < growth_max) break .{ 0, 0 };
        } else .{ large.ns / small.ns, large.bytes / small.bytes };
        if (time < growth_max and memory < growth_max) continue;
        failures += 1;
        std.debug.print("{t} \"{f}\" \"{f}\": {d} times the input takes {d} times the {s}\n", .{
            shape,
            std.zig.fmtString(first),
            std.zig.fmtString(second),
            growth,
            @max(time, memory),
            if (time > memory) "CPU time" else "memory",
        });
    };
    if (failures > 0) return error.CostIsNotLinear;
}

/// Fills `buffer` with whole tokens and returns the filled part. The count of
/// each token is even, so tokens that toggle a state end in the same state.
fn fill(buffer: []u8, first: []const u8, second: []const u8, shape: Shape) []const u8 {
    var end: usize = 0;
    const count = buffer.len / (first.len + second.len) / 2 * 2;
    for (0..count * 2) |index| {
        const token = switch (shape) {
            .alternating => if (index % 2 == 0) first else second,
            .nested => if (index < count) first else second,
        };
        @memcpy(buffer[end..][0..token.len], token);
        end += token.len;
    }
    return buffer[0..end];
}

const Cost = struct {
    ns: u64 = std.math.maxInt(u64),
    bytes: u64 = std.math.maxInt(u64),

    fn update(self: *Cost, other: Cost) void {
        self.ns = @min(self.ns, other.ns);
        self.bytes = @min(self.bytes, other.bytes);
    }
};

fn measure(
    comptime parse: fn (Allocator, []const u8) anyerror!void,
    io: Io,
    memory_buffer: []u8,
    input: []const u8,
) !Cost {
    var fixed: std.heap.FixedBufferAllocator = .init(memory_buffer);
    var counting: CountingAllocator = .init(fixed.allocator());
    const start = Io.Clock.cpu_thread.now(io);
    const bytes = if (parse(counting.allocator(), input)) counting.counts().peak else |err| switch (err) {
        error.OutOfMemory => memory_buffer.len,
        else => return err,
    };
    const elapsed = start.durationTo(Io.Clock.cpu_thread.now(io));
    return .{ .ns = @intCast(@max(elapsed.toNanoseconds(), 1)), .bytes = @max(bytes, 1) };
}

//! Statistics that the evaluation suites share.

const std = @import("std");

/// The Wilson 95% interval of the success rate, from 0 to 1.
pub fn wilson95(successes: u32, runs: u32) [2]f64 {
    if (runs == 0) return .{ 0, 0 };
    const n: f64 = @floatFromInt(runs);
    const p = @as(f64, @floatFromInt(successes)) / n;
    const z = 1.96;
    const center = (p + z * z / (2 * n)) / (1 + z * z / n);
    const radius = z * @sqrt((p * (1 - p) + z * z / (4 * n)) / n) / (1 + z * z / n);
    return .{
        if (successes == 0) 0 else center - radius,
        if (successes == runs) 1 else center + radius,
    };
}

test "the interval is wide for few runs and stays between 0 and 1" {
    const few = wilson95(3, 3);
    try std.testing.expectApproxEqAbs(0.438, few[0], 0.001);
    try std.testing.expectEqual(1, few[1]);
    try std.testing.expectEqual([2]f64{ 0, 0 }, wilson95(0, 0));
    try std.testing.expectEqual(0, wilson95(0, 1)[0]);
}

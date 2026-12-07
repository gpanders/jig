//! The times of the tests in one run: the slowest tests, the total and a time budget.

const std = @import("std");
const Io = std.Io;

pub const Report = struct {
    slowest: [shown]Entry = undefined,
    len: usize = 0,
    total: Io.Duration = .zero,

    pub const shown = 10;

    pub const Entry = struct {
        name: []const u8,
        duration: Io.Duration,
    };

    /// Adds the time of one test.
    pub fn add(report: *Report, name: []const u8, duration: Io.Duration) void {
        report.total.nanoseconds += duration.nanoseconds;
        var index = report.len;
        if (index == shown) {
            if (duration.nanoseconds <= report.slowest[shown - 1].duration.nanoseconds) return;
            index -= 1;
        } else {
            report.len += 1;
        }

        while (index > 0 and report.slowest[index - 1].duration.nanoseconds < duration.nanoseconds) : (index -= 1) {
            report.slowest[index] = report.slowest[index - 1];
        }

        report.slowest[index] = .{ .name = name, .duration = duration };
    }

    /// Writes the slowest tests and the total. Returns true when the total is over the budget.
    pub fn write(report: *const Report, writer: *Io.Writer, budget: ?Io.Duration) Io.Writer.Error!bool {
        try writer.writeAll("Slowest tests:\n");
        for (report.slowest[0..report.len]) |entry| try writer.print("  {f} {s}\n", .{ entry.duration, entry.name });
        try writer.print("Total: {f}", .{report.total});
        const over = if (budget) |limit| report.total.nanoseconds > limit.nanoseconds else false;
        if (over) try writer.print(", over the budget of {f}", .{budget.?});
        try writer.writeAll("\n");
        return over;
    }
};

/// Reads a whole number of seconds. Returns null when the value is missing or is not a number.
pub fn seconds(value: ?[]const u8) ?Io.Duration {
    const count = std.fmt.parseUnsigned(u32, value orelse return null, 10) catch return null;
    return .fromSeconds(count);
}

const testing = std.testing;

test "the report lists the slowest tests first and the total" {
    var report: Report = .{};
    report.add("fast", .fromMilliseconds(5));
    report.add("slow", .fromSeconds(3));
    report.add("middle", .fromMilliseconds(250));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(!try report.write(&out.writer, null));
    try testing.expectEqualStrings(
        \\Slowest tests:
        \\  3s slow
        \\  250ms middle
        \\  5ms fast
        \\Total: 3.255s
        \\
    , out.written());
}

test "the report keeps only the slowest tests" {
    var report: Report = .{};
    for (0..Report.shown + 5) |index| {
        report.add("test", .fromMilliseconds(@intCast(index)));
    }

    try testing.expectEqual(Report.shown, report.len);
    try testing.expectEqual(Report.shown + 4, report.slowest[0].duration.toMilliseconds());
    try testing.expectEqual(5, report.slowest[Report.shown - 1].duration.toMilliseconds());
    try testing.expectEqual((Report.shown + 5) * (Report.shown + 4) / 2, report.total.toMilliseconds());
}

test "a total over the budget is reported" {
    var report: Report = .{};
    report.add("slow", .fromSeconds(3));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(!try report.write(&out.writer, .fromSeconds(3)));
    out.clearRetainingCapacity();
    try testing.expect(try report.write(&out.writer, .fromSeconds(2)));
    try testing.expectEqualStrings(
        \\Slowest tests:
        \\  3s slow
        \\Total: 3s, over the budget of 2s
        \\
    , out.written());
}

test "seconds are read from a whole number" {
    try testing.expectEqual(Io.Duration.fromSeconds(90), seconds("90").?);
    try testing.expectEqual(null, seconds(null));
    try testing.expectEqual(null, seconds(""));
    try testing.expectEqual(null, seconds("1.5"));
}

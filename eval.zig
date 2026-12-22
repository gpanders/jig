const std = @import("std");

const docs = @import("eval/docs.zig");
const ergonomics = @import("eval/ergonomics.zig");

const suites = .{ ergonomics, docs };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try dispatch(suites, init, args[1..], &stdout.interface);
}

fn dispatch(comptime available: anytype, init: anytype, args: []const []const u8, usage: *std.Io.Writer) !void {
    if (args.len > 0) {
        inline for (available) |suite| {
            if (std.mem.eql(u8, args[0], suite.name)) return suite.run(init, args[1..]);
        }
    }
    try usage.writeAll("Usage: eval SUITE COMMAND [ARGS]\n\nSuites:\n");
    inline for (available) |suite| try usage.print("  {s: <12} {s}\n", .{ suite.name, suite.summary });
    try usage.flush();
    if (args.len > 0) return error.UnknownSuite;
}

test {
    inline for (suites) |suite| _ = suite;
}

fn TestSuite(comptime label: []const u8) type {
    return struct {
        const name = label;
        const summary = "Check " ++ label;

        fn run(seen: *[]const u8, args: []const []const u8) !void {
            try std.testing.expectEqual(2, args.len);
            try std.testing.expectEqualStrings("analyze", args[0]);
            try std.testing.expectEqualStrings("--", args[1]);
            seen.* = name;
        }
    };
}

test "a suite receives the arguments after its name" {
    const available = .{ TestSuite("first"), TestSuite("second") };
    var seen: []const u8 = "";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try dispatch(available, &seen, &.{ "second", "analyze", "--" }, &out.writer);
    try std.testing.expectEqualStrings("second", seen);
    try std.testing.expectEqual(0, out.written().len);
}

test "usage lists suites when no suite or an unknown suite is given" {
    const available = .{ TestSuite("first"), TestSuite("second") };
    var seen: []const u8 = "";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try dispatch(available, &seen, &.{}, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "second") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Check first") != null);
    try std.testing.expectError(error.UnknownSuite, dispatch(available, &seen, &.{"missing"}, &out.writer));
    try std.testing.expectEqualStrings("", seen);
}

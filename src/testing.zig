//! Generic test support: fault-injecting allocators, simulation harness,
//! temporary directories, queue watchdog, fuzzing helpers, and test paths.

const std = @import("std");
const builtin = @import("builtin");

const test_options = @import("test_options");

/// Whether the test build includes only the tests that match a filter.
pub const filtered = test_options.filtered;
/// Directory of compiled tree-sitter test grammars, or empty when built with `-Dtree-sitter=false`.
pub const grammars_dir = test_options.grammars_dir;

pub const growth = @import("testing/growth.zig");
pub const GuardAllocator = @import("testing/GuardAllocator.zig");
pub const Sim = @import("testing/Sim.zig");
pub const TempDir = @import("testing/TempDir.zig");

/// An allocator that fails only the allocation at `fail_index`. Later
/// allocations succeed, so code that ignores the failure keeps running.
pub const FailOnce = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,

    pub fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
    }
};

/// Closes a queue after a while, so a test that waits for an event fails and
/// does not hang.
pub fn Watchdog(comptime Queue: type) type {
    return struct {
        io: std.Io,
        future: std.Io.Future(void),

        const Self = @This();

        pub fn start(io: std.Io, queue: *Queue) !Self {
            return .{ .io = io, .future = try io.concurrent(closeLater, .{ io, queue }) };
        }

        pub fn stop(self: *Self) void {
            self.future.cancel(self.io);
        }

        fn closeLater(io: std.Io, queue: *Queue) void {
            io.sleep(.fromSeconds(10), .awake) catch return;
            queue.close(error.Closed);
        }
    };
}

/// Encodes integer choices for a Smith corpus.
pub fn fuzzChoices(comptime choices: []const u64) []const u8 {
    return comptime blk: {
        var bytes: [choices.len * 8]u8 = undefined;
        for (choices, 0..) |value, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], value, .little);
        const encoded = bytes;
        break :blk &encoded;
    };
}

/// Encodes a byte slice for a Smith corpus.
pub fn fuzzSlice(comptime input: []const u8) []const u8 {
    const len: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, @intCast(input.len)));
    return &len ++ input;
}

/// Runs a byte-slice fuzz target with a bounded input buffer and verifies at
/// compile time that every corpus entry fits within `max_len`.
pub fn fuzzBytes(
    comptime max_len: u32,
    comptime testOne: fn ([]const u8) anyerror!void,
    comptime corpus: []const []const u8,
) !void {
    const encoded = comptime blk: {
        var out: [corpus.len][]const u8 = undefined;
        for (corpus, 0..) |entry, i| {
            if (entry.len > max_len) {
                @compileError("fuzz corpus entry exceeds max_len");
            }
            out[i] = fuzzSlice(entry);
        }
        break :blk out;
    };
    const runner = struct {
        fn call(_: void, smith: *std.testing.Smith) anyerror!void {
            var buffer: [max_len]u8 = undefined;
            try testOne(buffer[0..smith.slice(&buffer)]);
        }
    }.call;
    try std.testing.fuzz({}, runner, .{ .corpus = &encoded });
}

/// Path to the installed `jig` binary for tests that spawn it.
pub fn builtJig(gpa: std.mem.Allocator, io: std.Io) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(
        io,
        test_options.jig_exe,
        gpa,
    );
}

test "a fuzz test without --fuzz runs each corpus input and an empty input" {
    if (builtin.fuzz) return error.SkipZigTest;
    const Inputs = struct {
        const Self = @This();

        seen: [3][]const u8 = undefined,
        len: usize = 0,

        fn one(self: *Self, smith: *std.testing.Smith) anyerror!void {
            self.seen[self.len] = smith.in.?;
            self.len += 1;
        }
    };

    var inputs: Inputs = .{};
    try std.testing.fuzz(&inputs, Inputs.one, .{ .corpus = &.{ "a", "bc" } });
    try std.testing.expectEqual(3, inputs.len);
    try std.testing.expectEqualStrings("a", inputs.seen[0]);
    try std.testing.expectEqualStrings("bc", inputs.seen[1]);
    try std.testing.expectEqualStrings("", inputs.seen[2]);
}

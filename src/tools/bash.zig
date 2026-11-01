const std = @import("std");
const tools = @import("../tools.zig");

pub const definition = .{
    .name = "bash",
    .description =
    \\Run a command with bash -c in cwd. Stdin is empty and stdout and stderr are
    \\merged. timeout is whole seconds, 1 to 600; the process group is killed on
    \\timeout or on user interrupt. The result is the last 2000 lines or 50 KB of
    \\output, then a status line with the exit code and elapsed time. A non-zero
    \\exit code is a normal result, not an error.
    ,
    .Args = Args,
    .run = run,
};

pub const Args = struct {
    command: []const u8,
    timeout: u32,
    cwd: []const u8,

    pub const field_docs = .{
        .command = "Command to run with bash -c.",
        .timeout = "Seconds before the process group is killed, 1 to 600.",
        .cwd = "Working directory for the command.",
    };
};

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    _ = ctx;
    _ = arena;
    _ = args;
    return error.NotImplemented;
}

const testing = std.testing;
const support = @import("test_support.zig");

fn bashJson(arena: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"command\":\"{s}\",\"timeout\":{d},\"cwd\":\"{s}\"}}", .{ command, timeout, cwd });
}

test "bash reports a zero exit code" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", try bashJson(arena, "echo hi", dir.root, 10));
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "hi\n[exit code 0, elapsed "));
    _ = try support.expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expectEqualStrings(result.text, result.display);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", try bashJson(arena, "exit 3", dir.root, 10));
    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[exit code 3, elapsed ");
}

test "bash merges stderr into the output" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", try bashJson(arena, "echo out; echo err 1>&2", dir.root, 10));
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "out\n") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "err\n") != null);
}

test "bash keeps the tail of a long output" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", try bashJson(arena, "seq 1 3000", dir.root, 20));
    try testing.expect(!result.is_error);
    var it = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings("1001", it.next().?);
    try testing.expect(std.mem.indexOf(u8, result.text, "\n3000\n[exit code 0, elapsed ") != null);
}

test "bash keeps a tail of one long line without newlines" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const command = "head -c 200000 /dev/zero | tr '\\0' x";
    const result = dir.call(arena, "bash", try bashJson(arena, command, dir.root, 20));
    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(result.text.len > 40 * 1024);
    try testing.expect(std.mem.indexOfScalar(u8, result.text, 'x') != null);
}

test "bash runs in the requested cwd" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sub = try dir.path(arena, "sub");
    _ = try dir.write(arena, "sub/keep.txt", "x");

    const result = dir.call(arena, "bash", try bashJson(arena, "pwd", sub, 10));
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, sub));
}

test "bash reports a missing cwd as an error" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const missing = try dir.path(arena, "nope");

    const result = dir.call(arena, "bash", try bashJson(arena, "pwd", missing, 10));
    try testing.expect(result.is_error);
}

test "bash timeout kills the command and reports it" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = dir.call(arena, "bash", try bashJson(arena, "sleep 30", dir.root, 1));
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash timeout holds while the output never stops" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = dir.call(arena, "bash", try bashJson(arena, "yes", dir.root, 1));
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash timeout kills a backgrounded child" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const command = "sleep 30 & echo $! > child.pid; wait";
    const result = dir.call(arena, "bash", try bashJson(arena, command, dir.root, 1));
    _ = try support.expectStatus(result.text, "[timed out after 1s, killed, elapsed ");

    const check = try std.fmt.allocPrint(arena, "cd '{s}' && (kill -0 $(cat child.pid) 2>/dev/null && echo alive || echo gone)", .{dir.root});
    var gone = false;
    for (0..40) |_| {
        const probe = dir.call(arena, "bash", try bashJson(arena, check, dir.root, 10));
        if (std.mem.indexOf(u8, probe.text, "gone") != null) {
            gone = true;
            break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(gone);
}

test "bash elapsed time is measured" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", try bashJson(arena, "sleep 0.3", dir.root, 10));
    try testing.expect(!result.is_error);
    const elapsed = try support.expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.25);
    try testing.expect(elapsed <= 2.0);

    const measured = @as(f64, @floatFromInt(result.elapsed_ns.?)) / std.time.ns_per_s;
    try testing.expectApproxEqAbs(elapsed, measured, 0.05);
}

test "bash interrupt stops the command within a second" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const thread = try std.Thread.spawn(.{}, support.setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = dir.call(arena, "bash", try bashJson(arena, "sleep 30", dir.root, 60));
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bash interrupt holds while the output never stops" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const thread = try std.Thread.spawn(.{}, support.setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = dir.call(arena, "bash", try bashJson(arena, "yes", dir.root, 60));
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try support.expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

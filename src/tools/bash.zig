const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "bash",
    .description =
    \\Run a command with bash in cwd. Stdin is empty and stdout and stderr are
    \\merged. timeout is whole seconds; the process group is killed on
    \\timeout or on user interrupt. The result is the last 2000 lines or 50 KB of
    \\output, then a status line with the exit code and elapsed time. A non-zero
    \\exit code is a normal result, not an error.
    ,
    .Args = Args,
    .run = run,
};

pub const Args = struct {
    command: schema.String(.{ .description = "Command to run with bash." }),
    timeout: schema.Integer(.{ .description = "Seconds before the process group is killed.", .min = 1, .max = 1800 }),
    cwd: schema.String(.{ .description = "Working directory for the command." }),
};

const Killed = enum(u8) { none, timed_out, aborted };

const Watch = struct {
    pid: std.posix.pid_t,
    io: std.Io,
    abort: *const tools.Abort,
    start: std.Io.Timestamp,
    timeout_ns: i96,
    /// Written only by the watcher; the caller reads it after join.
    killed: Killed = .none,
    done: std.atomic.Value(bool) = .init(false),
};

fn watch(w: *Watch) void {
    while (!w.done.load(.acquire)) {
        if (w.abort.isSet()) {
            if (w.killed == .none) w.killed = .aborted;
            std.posix.kill(-w.pid, .KILL) catch {};
            continue;
        }
        const elapsed = w.start.untilNow(w.io, .awake).nanoseconds;
        if (elapsed >= w.timeout_ns) {
            if (w.killed == .none) w.killed = .timed_out;
            std.posix.kill(-w.pid, .KILL) catch {};
            continue;
        }
        // Sleep until the deadline or until the abort signal wakes us.
        // The abort signal wakes this at once; the short slice only bounds how
        // often the done flag is seen after the command finished on its own.
        const slice_ns = @min(w.timeout_ns - elapsed, 5 * std.time.ns_per_ms);
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(slice_ns), .clock = .awake } };
        _ = w.abort.wait(w.io, timeout);
    }
}

fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    for (0..max) |_| end = std.mem.lastIndexOfScalar(u8, text[0..end], '\n') orelse return text;
    return text[end + 1 ..];
}

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    const script = try std.fmt.allocPrint(arena, "exec 2>&1; {s}", .{args.command.value});
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-c", script },
        .cwd = .{ .path = args.cwd.value },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer if (child.id != null) child.kill(ctx.io);

    const start = std.Io.Clock.awake.now(ctx.io);
    var watch_state: Watch = .{
        .pid = child.id.?,
        .io = ctx.io,
        .abort = ctx.abort,
        .start = start,
        .timeout_ns = @as(i96, args.timeout.value) * std.time.ns_per_s,
    };
    const watcher = try std.Thread.spawn(.{}, watch, .{&watch_state});

    var buffer: [2 * tools.max_output_bytes]u8 = undefined;
    var length: usize = 0;
    var read_buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(ctx.io, &read_buffer);
    while (true) {
        if (length == buffer.len) {
            const keep = buffer[buffer.len - tools.max_output_bytes ..];
            std.mem.copyForwards(u8, buffer[0..keep.len], keep);
            length = keep.len;
        }
        const size = try reader.interface.readSliceShort(buffer[length..]);
        if (size == 0) break;
        length += size;
    }

    const term = try child.wait(ctx.io);
    watch_state.done.store(true, .release);
    watcher.join();
    const killed = watch_state.killed;

    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const status = switch (killed) {
        .aborted => try std.fmt.allocPrint(arena, "[aborted by user, elapsed {d:.2}s]", .{seconds}),
        .timed_out => try std.fmt.allocPrint(arena, "[timed out after {d}s, killed, elapsed {d:.2}s]", .{ args.timeout.value, seconds }),
        .none => blk: {
            const code: u32 = switch (term) {
                .exited => |code| code,
                .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
                else => 1,
            };
            break :blk try std.fmt.allocPrint(arena, "[exit code {d}, elapsed {d:.2}s]", .{ code, seconds });
        },
    };

    var data: []const u8 = buffer[0..length];
    if (data.len > tools.max_output_bytes) data = data[data.len - tools.max_output_bytes ..];
    if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
    const output = lastLines(data, tools.max_output_lines);
    const text = if (output.len == 0) status else try std.fmt.allocPrint(arena, "{s}\n{s}", .{ output, status });
    return .{ .text = text, .display = lastLines(text, 15), .elapsed_ns = elapsed_ns };
}
const testing = std.testing;

fn bash(dir: *tools.TestDir, command: []const u8, timeout: u32) tools.Output {
    return dir.call("bash", .{ .command = command, .timeout = timeout, .cwd = dir.root });
}

fn setFlagAfter(flag: *tools.Abort, ms: u64) void {
    std.Io.sleep(std.testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    flag.set(std.testing.io);
}

/// Checks the bash status line shape `PREFIX<seconds>s]` and returns the seconds.
fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    const last = it.first();
    try std.testing.expect(std.mem.startsWith(u8, last, prefix));
    try std.testing.expect(std.mem.endsWith(u8, last, "s]"));
    return std.fmt.parseFloat(f64, last[prefix.len .. last.len - 2]);
}

test "bash reports a zero exit code" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "echo hi", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "hi\n[exit code 0, elapsed "));
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expectEqualStrings(result.text, result.display);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "exit 3", 10);
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 3, elapsed ");
}

test "bash merges stderr into the output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "echo out; echo err 1>&2", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "out\n") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "err\n") != null);
}

test "bash keeps the tail of a long output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "seq 1 3000", 20);
    try testing.expect(!result.is_error);
    var it = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings("1001", it.next().?);
    try testing.expect(std.mem.indexOf(u8, result.text, "\n3000\n[exit code 0, elapsed ") != null);
}

test "bash keeps a tail of one long line without newlines" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "awk 'BEGIN{for(i=0;i<200000;i++)printf \"x\"}'", 20);
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(result.text.len > 40 * 1024);
    try testing.expect(std.mem.indexOfScalar(u8, result.text, 'x') != null);
}

test "bash runs in the requested cwd" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const sub = try dir.path("sub");
    _ = try dir.write("sub/keep.txt", "x");

    const result = bash(&dir, "pwd", 10);
    const in_sub = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = sub });
    try testing.expect(!result.is_error);
    try testing.expect(!in_sub.is_error);
    try testing.expect(std.mem.startsWith(u8, in_sub.text, sub));
}

test "bash reports a missing cwd as an error" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const missing = try dir.path("nope");

    const result = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = missing });
    try testing.expect(result.is_error);
}

test "bash accepts a cwd relative to the working directory" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    _ = try dir.write("sub/keep.txt", "x");
    const relative = try dir.relative("sub");

    const result = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = relative });
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, dir.root));
}

test "bash timeout kills a child that closed its stdout" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "exec >&-; sleep 30", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash timeout kills the command and reports it" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 30", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash timeout holds while the output never stops" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "yes", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash timeout kills a backgrounded child" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "sleep 30 & echo $! > child.pid; wait", 1);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");

    var gone = false;
    for (0..40) |_| {
        const probe = bash(&dir, "kill -0 $(cat child.pid) 2>/dev/null && echo alive || echo gone", 10);
        if (std.mem.indexOf(u8, probe.text, "gone") != null) {
            gone = true;
            break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(gone);
}

test "bash elapsed time is measured" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "sleep 0.3", 10);
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.25);
    try testing.expect(elapsed <= 2.0);

    const measured = @as(f64, @floatFromInt(result.elapsed_ns.?)) / std.time.ns_per_s;
    try testing.expectApproxEqAbs(elapsed, measured, 0.05);
}

test "bash interrupt stops the command within a second" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 30", 60);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bash interrupt holds while the output never stops" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "yes", 60);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

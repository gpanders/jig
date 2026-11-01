const std = @import("std");
const tools = @import("../tools.zig");
const os = @import("../os.zig");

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

const Killed = enum(u8) { none, timed_out, aborted };

const Watch = struct {
    pid: std.posix.pid_t,
    io: std.Io,
    abort: *const std.atomic.Value(bool),
    start: std.Io.Timestamp,
    timeout_ns: i96,
    killed: std.atomic.Value(Killed) = .init(.none),
    done: std.atomic.Value(bool) = .init(false),
};

fn watch(w: *Watch) void {
    while (!w.done.load(.acquire)) {
        const expired = w.start.untilNow(w.io, .awake).nanoseconds >= w.timeout_ns;
        if (w.abort.load(.acquire)) {
            if (w.killed.load(.acquire) == .none) w.killed.store(.aborted, .release);
            os.killGroup(w.pid);
        } else if (expired) {
            if (w.killed.load(.acquire) == .none) w.killed.store(.timed_out, .release);
            os.killGroup(w.pid);
        }
        std.Io.sleep(w.io, .fromMilliseconds(50), .awake) catch {};
    }
}

/// Keeps a bounded tail of the output in memory.
const Tail = struct {
    buffer: std.ArrayList(u8) = .empty,

    fn write(self: *Tail, arena: std.mem.Allocator, data: []const u8) void {
        self.buffer.appendSlice(arena, data) catch return;
        const limit = 4 * tools.max_output_bytes;
        if (self.buffer.items.len <= limit) return;
        const window = self.buffer.items[self.buffer.items.len - tools.max_output_bytes ..];
        const cut = if (std.mem.indexOfScalar(u8, window, '\n')) |index|
            self.buffer.items.len - tools.max_output_bytes + index + 1
        else
            limit;
        self.buffer.replaceRange(arena, 0, cut, &.{}) catch {};
    }

    fn render(self: *Tail) []const u8 {
        var data = self.buffer.items;
        if (data.len > tools.max_output_bytes) data = data[data.len - tools.max_output_bytes ..];
        if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
        return lastLines(data, tools.max_output_lines);
    }
};

fn lastLines(text: []const u8, max: usize) []const u8 {
    var start = text.len;
    var seen: usize = 0;
    while (start > 0) {
        start -= 1;
        if (text[start] == '\n') {
            seen += 1;
            if (seen == max) {
                start += 1;
                break;
            }
        }
    }
    return text[start..];
}

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    if (args.timeout < 1 or args.timeout > 600) return error.InvalidTimeout;

    const script = try std.fmt.allocPrint(arena, "exec 2>&1\n{s}", .{args.command});
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-c", script },
        .cwd = .{ .path = args.cwd },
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
        .timeout_ns = @as(i96, args.timeout) * std.time.ns_per_s,
    };
    const watcher = try std.Thread.spawn(.{}, watch, .{&watch_state});

    var tail: Tail = .{};
    var read_buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(ctx.io, &read_buffer);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const size = try reader.interface.readSliceShort(&chunk);
        if (size == 0) break;
        tail.write(arena, chunk[0..size]);
    }

    const term = try child.wait(ctx.io);
    const killed = watch_state.killed.load(.acquire);
    watch_state.done.store(true, .release);
    watcher.join();

    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const status = switch (killed) {
        .aborted => try std.fmt.allocPrint(arena, "[aborted by user, elapsed {d:.2}s]", .{seconds}),
        .timed_out => try std.fmt.allocPrint(arena, "[timed out after {d}s, killed, elapsed {d:.2}s]", .{ args.timeout, seconds }),
        .none => blk: {
            const code: u32 = switch (term) {
                .exited => |code| code,
                .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
                else => 1,
            };
            break :blk try std.fmt.allocPrint(arena, "[exit code {d}, elapsed {d:.2}s]", .{ code, seconds });
        },
    };

    const output = tail.render();
    const text = if (output.len == 0) status else try std.fmt.allocPrint(arena, "{s}\n{s}", .{ output, status });
    return .{ .text = text, .display = lastLines(text, 15), .elapsed_ns = elapsed_ns };
}

const testing = std.testing;
const support = @import("test_support.zig");

fn bashJson(arena: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout: u32) ![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (command) |byte| switch (byte) {
        '"' => try escaped.appendSlice(arena, "\\\""),
        '\\' => try escaped.appendSlice(arena, "\\\\"),
        else => try escaped.append(arena, byte),
    };
    return std.fmt.allocPrint(arena, "{{\"command\":\"{s}\",\"timeout\":{d},\"cwd\":\"{s}\"}}", .{ escaped.items, timeout, cwd });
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

    const command = "awk 'BEGIN{for(i=0;i<200000;i++)printf \"x\"}'";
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

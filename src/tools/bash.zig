const std = @import("std");
const tools = @import("../tools.zig");
const Abort = @import("../abort.zig").Abort;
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
    .execute = execute,
};

pub const Args = struct {
    command: schema.String(.{ .description = "Command to run with bash." }),
    timeout: schema.Integer(.{ .description = "Seconds before the process group is killed.", .min = 1, .max = 1800 }),
    cwd: schema.String(.{ .description = "Working directory for the command." }),
};

pub const Details = struct {
    /// Null unless the process exited on its own.
    exit_code: ?i32,
    elapsed_ms: u64,
    killed: Killed,
};

pub const Output = struct {
    /// The text the model sees.
    text: []const u8,
    details: Details,
};

pub const Killed = enum(u8) { none, timed_out, aborted };

/// The end of the command output: at least the last `max_output_bytes`.
const Tail = struct {
    buffer: [2 * tools.max_output_bytes]u8 = undefined,
    length: usize = 0,

    fn fill(tail: *Tail, reader: *std.Io.Reader) std.Io.Reader.ShortError!void {
        while (true) {
            if (tail.length == tail.buffer.len) {
                const keep = tail.buffer[tail.buffer.len - tools.max_output_bytes ..];
                std.mem.copyForwards(u8, tail.buffer[0..keep.len], keep);
                tail.length = keep.len;
            }
            const size = try reader.readSliceShort(tail.buffer[tail.length..]);
            if (size == 0) return;
            tail.length += size;
        }
    }
};

fn waitForStop(io: std.Io, abort: *const Abort, timeout: std.Io.Timeout) Killed {
    return if (abort.wait(io, timeout)) .aborted else .timed_out;
}

/// Removes terminal escape sequences: CSI, OSC and the other ESC sequences.
fn stripEscapes(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            out.appendAssumeCapacity(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i == text.len) break;
        switch (text[i]) {
            // Parameters and intermediates, then one final byte.
            '[' => {
                i += 1;
                while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) i += 1;
                i += 1;
            },
            // Ends with BEL or with ESC backslash.
            ']' => {
                i += 1;
                while (i < text.len and text[i] != 0x07 and !std.mem.startsWith(u8, text[i..], "\x1b\\")) i += 1;
                i += if (i < text.len and text[i] == 0x1b) 2 else 1;
            },
            // Intermediates, then one final byte.
            else => {
                while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) i += 1;
                i += 1;
            },
        }
    }
    return out.items;
}

fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    for (0..max) |_| end = std.mem.lastIndexOfScalar(u8, text[0..end], '\n') orelse return text;
    return text[end + 1 ..];
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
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

    // The output is read while the child is waited for, and waiting closes the
    // child's pipes, so the read end belongs to this function.
    const stdout = child.stdout.?;
    child.stdout = null;
    const pid = child.id.?;
    defer stdout.close(ctx.io);

    const start = std.Io.Clock.awake.now(ctx.io);
    var tail: Tail = .{};
    var read_buffer: [4096]u8 = undefined;
    var reader = stdout.reader(ctx.io, &read_buffer);
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(args.timeout.value), .clock = .awake } };

    const Done = union(enum) {
        output: std.Io.Reader.ShortError!void,
        exited: std.process.Child.WaitError!std.process.Child.Term,
        stop: Killed,
    };
    var done_buffer: [3]Done = undefined;
    var select: std.Io.Select(Done) = .init(ctx.io, &done_buffer);
    defer select.cancelDiscard();
    var read: ?std.Io.Reader.ShortError!void = null;
    var exited: ?std.process.Child.WaitError!std.process.Child.Term = null;
    var waiting = false;
    var killed: Killed = .none;
    // Canceling a wait loses the child unreaped, so an error kills the group and lets the wait finish.
    errdefer {
        std.posix.kill(-pid, .KILL) catch {};
        if (waiting and exited == null) while (select.await()) |done| {
            if (done == .exited) break;
        } else |_| {};
    }
    try select.concurrent(.output, Tail.fill, .{ &tail, &reader.interface });
    try select.concurrent(.stop, waitForStop, .{ ctx.io, ctx.abort, timeout });
    try select.concurrent(.exited, std.process.Child.wait, .{ &child, ctx.io });
    waiting = true;

    // A process that left the group can hold the pipe open after the command
    // exits, so a stop also ends the read.
    while (exited == null or (read == null and killed == .none)) switch (try select.await()) {
        .output => |result| read = result,
        .exited => |result| exited = result,
        .stop => |why| {
            killed = why;
            std.posix.kill(-pid, .KILL) catch {};
        },
    };
    select.cancelDiscard();
    const term = try exited.?;
    if (read) |result| try result;

    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const code: u32 = switch (term) {
        .exited => |value| value,
        .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
        else => 1,
    };
    const status = switch (killed) {
        .aborted => try std.fmt.allocPrint(arena, "[aborted by user, elapsed {d:.2}s]", .{seconds}),
        .timed_out => try std.fmt.allocPrint(arena, "[timed out after {d}s, killed, elapsed {d:.2}s]", .{ args.timeout.value, seconds }),
        .none => try std.fmt.allocPrint(arena, "[exit code {d}, elapsed {d:.2}s]", .{ code, seconds }),
    };

    var data: []const u8 = tail.buffer[0..tail.length];
    if (data.len > tools.max_output_bytes) data = data[data.len - tools.max_output_bytes ..];
    data = try stripEscapes(arena, data);
    if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
    const output = lastLines(data, tools.max_output_lines);
    const text = if (output.len == 0) status else try std.fmt.allocPrint(arena, "{s}\n{s}", .{ output, status });
    return .{
        .text = text,
        .details = .{
            .exit_code = if (killed == .none) @intCast(code) else null,
            .elapsed_ms = elapsed_ns / std.time.ns_per_ms,
            .killed = killed,
        },
    };
}
const testing = std.testing;

fn bash(dir: *tools.TestDir, command: []const u8, timeout: u32) tools.Result {
    return dir.call("bash", .{ .command = command, .timeout = timeout, .cwd = dir.root });
}

fn setFlagAfter(flag: *Abort, ms: u64) void {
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

    const details = try std.json.parseFromSlice(Details, dir.arena(), result.details_json, .{});
    try testing.expectEqual(Killed.none, details.value.killed);
    try testing.expectEqual(@as(?i32, 0), details.value.exit_code);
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

test "bash removes terminal escape sequences from the output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "printf '\\033[1;31mred\\033[0m \\033]0;title\\007\\033]8;;http://x\\033\\\\link\\033]8;;\\033\\\\ \\033(Bdone\\n'", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "red link done\n[exit code 0, elapsed "));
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
    const output = result.text[0..std.mem.lastIndexOfScalar(u8, result.text, '\n').?];
    try testing.expectEqual(tools.max_output_bytes, output.len);
    try testing.expectEqual(output.len, std.mem.countScalar(u8, output, 'x'));
}

test "bash reports a command killed by a signal as 128 plus the signal" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "kill -TERM $$", 10);
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 143, elapsed ");
}

test "bash runs in the requested cwd" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const sub = try dir.path("sub");
    _ = try dir.write("sub/keep.txt", "x");

    const in_sub = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = sub });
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

test "bash timeout kills a command that closed its output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "exec >&- 2>&-; sleep 30", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 5.0);
}

test "bash timeout kills the command and reports it" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 30", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 5.0);
}

test "bash timeout holds while the output never stops" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "yes", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 5.0);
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

test "bash timeout returns while a detached process keeps the output open" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "perl -e 'setpgrp(0, 0); open(F, \">holder.pid\"); print F $$; close F; sleep 30' & wait", 1);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;
    if (dir.read("holder.pid")) |text| {
        if (std.fmt.parseInt(std.posix.pid_t, text, 10)) |pid| std.posix.kill(pid, .KILL) catch {} else |_| {}
    } else |_| {}

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 5.0);
}

test "bash interrupt stops a command that closed its output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "exec >&- 2>&-; sleep 30", 60);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 5.0);
}

test "bash elapsed time is measured" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "sleep 0.3", 10);
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.25);
    try testing.expect(elapsed <= 5.0);

    const details = try std.json.parseFromSlice(Details, dir.arena(), result.details_json, .{});
    try testing.expectEqual(Killed.none, details.value.killed);
    const measured = @as(f64, @floatFromInt(details.value.elapsed_ms)) / std.time.ms_per_s;
    try testing.expectApproxEqAbs(elapsed, measured, 0.05);
}

test "bash interrupt stops the command" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ &dir.abort, 300 });
    defer thread.join();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 30", 60);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 5.0);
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
    try testing.expect(wall < 5.0);
}

/// The command and its working directory.
pub fn renderCall(ctx: tools.CallContext) std.mem.Allocator.Error!tools.Render {
    const args = std.json.parseFromSliceLeaky(Args, ctx.arena, ctx.args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .content = try tools.content.callLine(ctx.arena, ctx.name, ctx.args_json) };
    const params = try std.fmt.allocPrint(ctx.arena, "{s} ({s})", .{ args.command.value, args.cwd.value });
    return .{ .content = try tools.content.callLine(ctx.arena, ctx.name, params) };
}

/// The status while collapsed, the whole output once expanded.
pub fn renderResult(ctx: tools.ResultContext) std.mem.Allocator.Error!tools.Render {
    if (ctx.expanded) return .{ .content = try tools.content.text(ctx.arena, ctx.text) };
    const details = std.json.parseFromSliceLeaky(Details, ctx.arena, ctx.details_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .content = try tools.content.text(ctx.arena, lastLine(ctx.text)) };
    const seconds = @as(f64, @floatFromInt(details.elapsed_ms)) / std.time.ms_per_s;
    const line = switch (details.killed) {
        .aborted => try std.fmt.allocPrint(ctx.arena, "aborted after {d:.2}s", .{seconds}),
        .timed_out => try std.fmt.allocPrint(ctx.arena, "timed out after {d:.2}s", .{seconds}),
        .none => try std.fmt.allocPrint(ctx.arena, "exit {d}, {d:.2}s", .{ details.exit_code orelse 1, seconds }),
    };
    return .{ .content = try tools.content.text(ctx.arena, line) };
}

fn lastLine(text: []const u8) []const u8 {
    const body = std.mem.trimEnd(u8, text, "\n");
    const start = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |index| index + 1 else 0;
    return body[start..];
}

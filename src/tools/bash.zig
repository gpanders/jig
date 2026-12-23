const std = @import("std");
const builtin = @import("builtin");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const Signals = @import("../base/Signals.zig");
const workaround = @import("../base/workaround.zig");
const denials = @import("../sandbox/denials.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const helpers = @import("../testing.zig");
const OutputFile = @import("bash/OutputFile.zig");
const Jobs = @import("job.zig").Jobs;
const Registry = @import("registry.zig").Registry;
const schema = @import("schema.zig");
const tools = @import("tools.zig");

pub const definition = .{
    .name = "bash",
    .icon = "terminal",
    .description = "Run a bash command with empty stdin. Returns the last 2000 lines or 50 KB of merged stdout " ++
        "and stderr, the exit code and elapsed time. A nonzero exit code is a normal result. An interrupt kills " ++
        "the process group. The environment includes JIG_SESSION_ID, JIG_MODEL and JIG_THINKING.",
    .prompt = &.{
        "Use bash pipelines to filter large output with grep, head, tail or sed.",
    },
    .Args = Args,
    .execute = execute,
    .handles_detach = true,
};

/// Seconds that a command runs when the call sets no timeout.
const default_timeout = 120;

pub const Args = struct {
    command: schema.String(.{
        .description = "The command to run with bash. Each call starts in cwd or the session's working " ++
            "directory. Use cwd instead of prefixing with cd.",
    }),
    timeout: ?schema.Integer(.{
        .description = "Seconds before the process group is killed. Default: 120. A background job has none.",
        .min = 1,
        .max = 1800,
    }) = null,
    cwd: ?schema.String(.{
        .description = "The working directory of the command. Default: the working directory of the session.",
    }) = null,
};

pub const Details = struct {
    /// Null unless the process exited on its own.
    exit_code: ?i32,
    elapsed_ms: u64,
    killed: Killed,
};

pub const Output = struct {
    /// The text for the model.
    text: []const u8,
    /// The part of `text` that was not shown while the command ran. Null when
    /// nothing was shown.
    rest: ?[]const u8 = null,
    is_error: bool = false,
    details: Details = .{ .exit_code = null, .elapsed_ms = 0, .killed = .none },
    /// The job that the call started, read or stopped.
    job: ?JobView = null,
    /// The output of the command as the text holds it, without notes.
    output: ?[]const u8 = null,
    /// How many bytes of output came before `output` and are left out.
    omitted: u64 = 0,
    /// Sandbox denial lines recorded for this command.
    denied: []const []const u8 = &.{},
    /// Spill file path, written bytes and total output bytes for long output.
    file: ?[]const u8 = null,
    file_bytes: u64 = 0,
    file_total: u64 = 0,
    /// Optional MIME-bundled body forwarded from an underlying background tool.
    body: tools.content.Body = &.{},
};

/// Result data returned by `resultData`. Fields that do not apply are null.
pub const Data = struct {
    pub const KillReason = enum(u8) { timed_out, aborted, stopped };

    output: ?[]const u8 = null,
    code: ?i32 = null,
    /// The signal that killed a job.
    signal: ?u32 = null,
    killed: ?KillReason = null,
    /// Seconds that the command ran.
    elapsed: ?f64 = null,
    job: ?u32 = null,
    running: ?bool = null,
    /// How many bytes of output came before `output` and are left out.
    omitted: ?u64 = null,
    /// Sandbox denial lines recorded for this command.
    denied: ?[]const []const u8 = null,
    /// Spill file path, written bytes and total output bytes for long output.
    file: ?[]const u8 = null,
    file_bytes: ?u64 = null,
    file_total: ?u64 = null,
    /// Optional MIME-bundled body forwarded from an underlying background tool.
    body: ?tools.content.Body = null,
};

/// Structured details for a bash/job result: output, exit/kill status,
/// elapsed time and optional background job info.
pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    const omitted = if (output.omitted == 0) null else output.omitted;
    const denied = if (output.denied.len == 0) null else output.denied;
    const file_bytes = if (output.file != null) output.file_bytes else null;
    const file_total = if (output.file != null and output.file_total > output.file_bytes)
        output.file_total
    else
        null;
    const job = output.job orelse return .{
        .output = output.output,
        .code = output.details.exit_code,
        .killed = killReason(output.details.killed),
        .elapsed = @as(f64, @floatFromInt(output.details.elapsed_ms)) / std.time.ms_per_s,
        .omitted = omitted,
        .denied = denied,
        .file = output.file,
        .file_bytes = file_bytes,
        .file_total = file_total,
    };
    var result: Data = .{
        .output = output.output,
        .job = job.id,
        .omitted = omitted,
        .denied = denied,
        .file = output.file,
        .file_bytes = file_bytes,
        .file_total = file_total,
        .body = if (output.body.len > 0) output.body else null,
    };
    switch (job.state) {
        .started => {},
        .running => result.running = true,
        .ended => |status| {
            result.running = false;
            switch (status) {
                .exited => |code| result.code = @intCast(code),
                .signal => |signal| {
                    result.code = @intCast(128 + signal);
                    result.signal = signal;
                },
                .stopped => result.killed = .stopped,
                .completed => result.code = 0,
                .failed => result.code = 1,
            }
        },
    }
    return result;
}

pub const JobView = struct {
    id: u32,
    state: union(enum) {
        started,
        running,
        ended: Jobs.Status,
    },
};

pub const Killed = enum(u8) { none, timed_out, aborted, stopped };

fn killReason(killed: Killed) ?Data.KillReason {
    return switch (killed) {
        .none => null,
        .timed_out => .timed_out,
        .aborted => .aborted,
        .stopped => .stopped,
    };
}

fn waitForDetach(io: std.Io, detach: *Latch) bool {
    return detach.wait(io, .none);
}

/// The end of the command output: at least the last `max_output_bytes`.
const Tail = struct {
    buffer: []u8,
    length: usize = 0,
    /// Every byte read, including the bytes no longer in the buffer.
    total: u64 = 0,
    /// Shows each whole line of the output as it comes.
    context: ?*const tools.Context = null,
    /// The start of the bytes in the buffer that are not shown yet.
    pending: usize = 0,
    /// Room to clean the shown lines: each step of the cleaning can copy them.
    scratch: []u8 = &.{},
    /// Keeps all of a long output.
    file: ?OutputFile = null,

    fn fill(tail: *Tail, io: std.Io, file: std.Io.File) std.Io.File.Reader.Error!void {
        while (true) {
            if (tail.length == tail.buffer.len) {
                const keep = tail.buffer[tail.buffer.len - tools.max_output_bytes ..];
                @memmove(tail.buffer[0..keep.len], keep);
                tail.length = keep.len;
                tail.pending -|= tail.buffer.len - keep.len;
            }
            const size = file.readStreaming(
                io,
                &.{tail.buffer[tail.length..]},
            ) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            tail.length += size;
            tail.total += size;
            if (tail.file) |*kept| {
                kept.save(
                    io,
                    tail.buffer[0..tail.length],
                    tail.buffer[tail.length - size .. tail.length],
                    tail.total,
                    false,
                );
            }
            tail.show();
        }
    }

    fn show(tail: *Tail) void {
        const context = tail.context orelse return;
        const unshown = tail.buffer[tail.pending..tail.length];
        const end = (std.mem.findScalarLast(u8, unshown, '\n') orelse return) + 1;
        var scratch: std.heap.FixedBufferAllocator = .init(tail.scratch);
        const cleaned = clean(scratch.allocator(), unshown[0..end]) catch unreachable;
        if (cleaned.len > 0) context.show(cleaned);
        tail.pending += end;
    }

    /// The partial line that is not shown yet, then `notes`.
    fn rest(tail: *const Tail, arena: std.mem.Allocator, notes: []const u8) std.mem.Allocator.Error![]const u8 {
        const partial = try clean(arena, tail.buffer[tail.pending..tail.length]);
        const gap = if (partial.len > 0) "\n" else "";
        return std.mem.concat(arena, u8, &.{ partial, gap, notes });
    }
};

pub const Spilled = OutputFile.Spilled;

fn waitForStop(io: std.Io, abort: *Latch, stopped: ?*const Latch, timeout: std.Io.Timeout) Killed {
    if (!abort.wait(io, timeout)) return .timed_out;
    if (stopped) |flag| if (flag.isSet()) return .stopped;
    return .aborted;
}

/// `text` as a terminal shows it, without escape sequences.
pub fn clean(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return dropOverwritten(arena, try stripEscapes(arena, text));
}

/// Removes terminal escape sequences: CSI, OSC and the other ESC sequences.
fn stripEscapes(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) {
        return text;
    }
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            out.appendAssumeCapacity(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i == text.len) {
            break;
        }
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
                while (i < text.len and
                    text[i] != 0x07 and
                    !std.mem.startsWith(u8, text[i..], "\x1b\\"))
                {
                    i += 1;
                }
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

/// Keeps the text after the last carriage return of each line, as a terminal shows it.
fn dropOverwritten(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\r') == null) {
        return text;
    }
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const shown = std.mem.trimEnd(u8, line, "\r");
        out.appendSliceAssumeCapacity(
            shown[if (std.mem.findScalarLast(u8, shown, '\r')) |i| i + 1 else 0..],
        );
        if (lines.index != null) {
            out.appendAssumeCapacity('\n');
        }
    }
    return out.items;
}

/// The last `max` lines of `text`.
pub fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    for (0..max) |_| end = std.mem.findScalarLast(u8, text[0..end], '\n') orelse return text;
    return text[end + 1 ..];
}

fn findBash(arena: std.mem.Allocator, io: std.Io, path_env: []const u8) ![:0]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path_env, ':');
    while (dirs.next()) |dir| {
        // The child runs in its own cwd, where a relative entry names another directory.
        if (!std.Io.Dir.path.isAbsolute(dir)) {
            continue;
        }
        const path = try arena.printSentinel("{s}/bash", .{dir}, 0);
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return error.BashNotFound;
}

/// Builds the command environment from the call environment plus jig metadata.
/// Commands with per-command sandbox rules include `call` to tag denials.
fn environOf(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    call: ?u64,
) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(arena);
    try map.putPosixBlock(ctx.env.environ.block.view());
    _ = map.swapRemove(sandbox.call_variable);
    const names = [_][]const u8{ "JIG_SESSION_ID", "JIG_MODEL", "JIG_THINKING" };
    const values = [_]?[]const u8{
        ctx.env.metadata.session,
        ctx.env.metadata.model,
        ctx.env.metadata.thinking,
    };
    for (names, values) |name, value| {
        if (value) |shown| try map.put(name, shown) else _ = map.swapRemove(name);
    }
    if (call) |id| try map.put(sandbox.call_variable, try arena.print("{d}", .{id}));
    return map;
}

/// Starts `bash -c command` as the leader of a new process group.
fn spawnSession(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    command: []const u8,
    cwd: []const u8,
    output: std.Io.File,
    call: u64,
) !std.posix.pid_t {
    const io = ctx.env.io;
    const shell = try findBash(arena, io, ctx.env.environ.getPosix("PATH") orelse "/usr/bin:/bin");
    const launcher = if (ctx.env.sandbox) |limits| limits.launcher else null;
    const environ = try environOf(ctx, arena, if (launcher != null) call else null);
    var dir = std.Io.Dir.cwd().openDir(io, cwd, .{}) catch |err| {
        return tools.pathError(ctx.detail(), arena, cwd, err);
    };
    defer dir.close(io);
    const child = if (launcher) |jig| child: {
        var tag_buffer: [denials.max_tag]u8 = undefined;
        // lint-ignore: J011 -- the launcher exists only with a sandbox
        const limits = ctx.env.sandbox.?;
        const pid = if (limits.watch) |watch| watch.pid else std.c.getpid();
        const profile = try sandbox.tagged(arena, limits.profile, denials.tag(&tag_buffer, pid, call));
        break :child try sandbox.spawn(arena, io, jig, profile, .{
            .argv = &.{ shell, "-c", command },
            .cwd = .{ .dir = dir },
            .environ_map = &environ,
            .stdin = .ignore,
            .stdout = .{ .file = output },
            .stderr = .{ .file = output },
        });
    } else try std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = shell } },
        .argv = &.{ "bash", "-c", command },
        .cwd = .{ .dir = dir },
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
        .pgid = 0,
    });
    // lint-ignore: J011 -- a spawned child has an id until it is waited for
    return child.id.?;
}

/// Fails the call with `text` as the reason.
pub fn invalid(detail: tools.Detail, text: []const u8) error{InvalidArguments} {
    detail.set(text);
    return error.InvalidArguments;
}

/// The text for the model: the last lines of `data`, the end of `total`
/// bytes of output, with terminal escapes removed, then `status`.
pub const Shaped = struct {
    text: []const u8,
    /// The part of `text` that is output.
    output: []const u8,
    /// The part of `text` after the output.
    notes: []const u8,
    /// How many bytes of output came before `output` and are left out.
    omitted: u64,
};

/// The text for the model: a note when output was cut, which names the
/// file that keeps all of it, the output, the `denied` lines, then the `status` line.
pub fn shape(
    arena: std.mem.Allocator,
    available: []const u8,
    total: u64,
    denied: []const []const u8,
    status: []const u8,
    spilled: ?Spilled,
) !Shaped {
    var data = available;
    const newline = data.len > 0 and data[data.len - 1] == '\n';
    if (newline) {
        data = data[0 .. data.len - 1];
    }
    const kept = lastLines(data, tools.max_output_lines);
    const omitted = total - kept.len - @intFromBool(newline);
    const output = try clean(arena, kept);
    var text: std.ArrayList(u8) = .empty;
    if (omitted > 0) try writeOmitted(arena, &text, omitted, kept.len < data.len, spilled);
    const start = text.items.len;
    if (output.len > 0) {
        try text.print(arena, "{s}\n", .{output});
    }
    const end = if (output.len > 0) start + output.len + @intFromBool(newline) else start;
    const notes = text.items.len;
    for (denied) |line| try text.print(arena, "[{s}]\n", .{line});
    try text.appendSlice(arena, status);
    return .{
        .text = text.items,
        .output = text.items[start..end],
        .notes = text.items[notes..],
        .omitted = omitted,
    };
}

/// Appends the note for output that was cut to `text`. It names the file
/// that keeps all of the output.
pub fn writeOmitted(
    arena: std.mem.Allocator,
    text: *std.ArrayList(u8),
    omitted: u64,
    lines_cut: bool,
    spilled: ?Spilled,
) std.mem.Allocator.Error!void {
    try text.print(arena, "[{d} earlier bytes omitted", .{omitted});
    if (lines_cut) try text.print(arena, ", last {d} lines kept", .{tools.max_output_lines});
    if (spilled) |file| {
        if (file.failure) |failure| {
            try text.print(arena, "; the output file failed: {s}", .{failure});
        } else if (file.bytes < file.total) {
            try text.print(arena, "; the first {s} of {s} is in {s}", .{
                try tools.sizeText(arena, file.bytes),
                try tools.sizeText(arena, file.total),
                file.path,
            });
        } else {
            try text.print(arena, "; all output is in {s}", .{file.path});
        }
    }
    try text.appendSlice(arena, "]\n");
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const command = args.command.value;
    const cwd = try ctx.resolve(arena, if (args.cwd) |given| given.value else ".");
    if (ctx.call.background) {
        const job_handle = ctx.call.job orelse return invalid(ctx.detail(), "background jobs are not available here");
        return handoffJob(ctx, arena, job_handle, command, cwd);
    }
    const timeout = if (args.timeout) |given| given.value else default_timeout;
    return runCommand(ctx, arena, command, cwd, timeout);
}

/// At most this many denials show, so that a command that is denied in a
/// loop does not fill the result.
const max_explained = 8;

/// A line for each thing that the sandbox denied.
pub fn explain(
    env: tools.Env,
    arena: std.mem.Allocator,
    denied: []const denials.Denial,
) std.mem.Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const render: tools.RenderContext = .{ .cwd = if (env.sandbox) |limits| limits.cwd else "" };
    for (denied[0..@min(denied.len, max_explained)]) |denial| {
        const access: ?sandbox.Access = if (std.mem.startsWith(u8, denial.operation, "file-write"))
            .write
        else if (std.mem.startsWith(u8, denial.operation, "file-read"))
            .read
        else
            null;
        const what = if (access) |given| switch (given) {
            .write => "a write to",
            .read => "a read of",
        } else if (std.mem.startsWith(u8, denial.operation, "network"))
            "a connection to"
        else if (std.mem.startsWith(u8, denial.operation, "process-exec"))
            "running"
        else if (std.mem.eql(u8, denial.operation, "signal"))
            "a signal to"
        else
            denial.operation;
        const target = if (std.mem.eql(u8, denial.operation, "signal"))
            signalled(denial.target)
        else
            render.path(denial.target);
        var out: std.ArrayList(u8) = .empty;
        try out.print(
            arena,
            "sandbox denied {s}{s}{s} by {s}",
            .{ what, if (target.len == 0) "" else " ", target, denial.process },
        );
        const hints = if (env.sandbox) |limits| limits.hints else null;
        if (access != null and hints != null and denial.target.len > 0) {
            const names = try hints.?.may(hints.?.ctx, arena, env.sandbox.?.places, access.?, denial.target);
            if (names.len > 0) {
                try out.print(
                    arena,
                    "; {s} may {s} there",
                    .{ try std.mem.join(arena, ", ", names), if (access.? == .write) "write" else "read" },
                );
            }
        }
        try lines.append(arena, out.items);
    }
    if (denied.len > max_explained) {
        try lines.append(arena, try arena.print("sandbox denied {d} more", .{denied.len - max_explained}));
    }
    return lines.items;
}

/// The process in the target of a signal denial, such as `others [sleep(12)] signum:15`.
fn signalled(target: []const u8) []const u8 {
    const start = std.mem.findScalar(u8, target, '[') orelse return target;
    const end = std.mem.findScalarPos(u8, target, start, ']') orelse return target;
    return target[start + 1 .. end];
}

pub fn statusLine(buffer: []u8, id: u32, status: Jobs.Status, seconds: f64) []const u8 {
    return switch (status) {
        .exited => |code| std.mem.print(
            buffer,
            "job {d} ended with exit code {d}, elapsed {d:.2}s",
            .{ id, code, seconds },
        ),
        .signal => |signal| std.mem.print(
            buffer,
            "job {d} was killed by signal {d}, elapsed {d:.2}s",
            .{ id, signal, seconds },
        ),
        .stopped => std.mem.print(buffer, "job {d} was stopped after {d:.2}s", .{ id, seconds }),
        .completed => std.mem.print(buffer, "job {d} completed after {d:.2}s", .{ id, seconds }),
        .failed => std.mem.print(buffer, "job {d} failed after {d:.2}s", .{ id, seconds }),
    } catch buffer[0..0];
}

fn killGroup(signals: Signals, pid: std.posix.pid_t) void {
    // ziglint-ignore: Z026 -- the group may already be gone
    signals.send(.{ .group = pid }, .kill) catch {};
}

/// A pipe for the output of a command: one for stdout and stderr keeps their
/// order and keeps all child output off the terminal.
const Spawned = struct {
    pid: std.posix.pid_t,
    output: std.Io.File,
    call: sandbox.Call,
    signals: Signals,

    fn childOf(pid: std.posix.pid_t) std.process.Child {
        return .{
            .id = pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
    }

    fn child(self: Spawned) std.process.Child {
        return childOf(self.pid);
    }
};

fn spawn(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    command: []const u8,
    cwd: []const u8,
) !Spawned {
    const calls = if (ctx.env.sandbox) |limits| limits.calls else null;
    const call: sandbox.Call = if (calls) |found|
        .{ .calls = found, .id = try found.start(ctx.env.io, ctx.env.sandbox, ctx.env.metadata.agent_id orelse "") }
    else
        .{};
    errdefer call.end(ctx.env.io);
    comptime workaround.recheckAfter("0.17.1", "std.Io cannot create a pipe");
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const output: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    errdefer output.close(ctx.env.io);
    const write_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer write_end.close(ctx.env.io);
    const pid = try spawnSession(ctx, arena, command, cwd, write_end, call.id);
    return .{ .pid = pid, .output = output, .call = call, .signals = ctx.env.signals };
}

const DetachedProcess = struct {
    pid: std.posix.pid_t,
    output: std.Io.File,
    call: sandbox.Call,
    signals: Signals,
    drained: std.Io.Event = .unset,
    spill: Locked(SpillState) = .init(.{}),

    const SpillState = struct {
        file: ?OutputFile = null,
        /// Keeps a copy of buffered output bytes until the spill file opens (for threshold spilling).
        prefix: std.ArrayList(u8) = .empty,
        lines: u64 = 0,
        total: u64 = 0,
    };

    fn create(
        gpa: std.mem.Allocator,
        spawned: Spawned,
        seen: []const u8,
        total: u64,
        file: ?OutputFile,
    ) std.mem.Allocator.Error!*DetachedProcess {
        const state = try gpa.create(DetachedProcess);
        errdefer gpa.destroy(state);
        state.* = .{
            .pid = spawned.pid,
            .output = spawned.output,
            .call = spawned.call,
            .signals = spawned.signals,
            .spill = .init(.{
                .lines = std.mem.countScalar(u8, seen, '\n'),
                .total = @max(total, seen.len),
            }),
        };
        const spill = &state.spill.inner;
        if (file) |given| spill.file = try given.dupe(gpa);
        errdefer if (spill.file) |owned| {
            owned.spill.deinit(gpa);
            gpa.free(owned.name);
        };
        if (spill.file) |f| if (f.file == null) {
            try spill.prefix.appendSlice(gpa, seen);
        };
        errdefer spill.prefix.deinit(gpa);
        return state;
    }

    fn start(
        jobs: *Jobs,
        agent_id: []const u8,
        call_id: []const u8,
        command: []const u8,
        spawned: Spawned,
        seen: []const u8,
        total: u64,
        started: std.Io.Timestamp,
        file: ?OutputFile,
    ) Jobs.Error!u32 {
        const state = try create(jobs.gpa, spawned, seen, total, file);
        errdefer deinit(jobs.gpa, jobs.io, state);
        return jobs.startTask(agent_id, .{
            .tool = "bash",
            .icon = "terminal",
            .label = command,
            .call_id = call_id,
            .started = started,
            .seen = seen,
            .total = total,
            .sandbox_call = spawned.call.id,
            .spill_fn = readSpill,
            .state = state,
            .run = run,
            .deinit = deinit,
        });
    }

    fn readSpill(
        raw: *anyopaque,
        arena: std.mem.Allocator,
        io: std.Io,
        total: u64,
    ) std.mem.Allocator.Error!?Spilled {
        const self: *DetachedProcess = @ptrCast(@alignCast(raw));
        const guard = self.spill.lock(io);
        defer guard.unlock(io);
        if (guard.value.file) |*file| {
            return file.spilled(arena, @max(total, guard.value.total));
        }
        return null;
    }

    fn readAll(self: *DetachedProcess, handle: Jobs.Handle) bool {
        const io = handle.io();
        defer self.drained.set(io);
        var buffer: [4096]u8 = undefined;
        while (true) {
            const got = self.output.readStreaming(io, &.{&buffer}) catch |err| return err == error.EndOfStream;
            const chunk = buffer[0..got];
            self.recordSpill(handle.gpa(), io, chunk);
            handle.append(chunk);
        }
    }

    fn recordSpill(self: *DetachedProcess, gpa: std.mem.Allocator, io: std.Io, chunk: []const u8) void {
        const guard = self.spill.lock(io);
        defer guard.unlock(io);
        const spill = guard.value;
        spill.lines += std.mem.countScalar(u8, chunk, '\n');
        spill.total += chunk.len;
        const file = if (spill.file) |*f| f else return;
        const many_lines = spill.lines > tools.max_output_lines;
        if (file.file == null) {
            // ziglint-ignore: Z026
            spill.prefix.appendSlice(gpa, chunk) catch {};
            if (many_lines or spill.total > tools.max_output_bytes) {
                file.save(io, spill.prefix.items, "", spill.total, many_lines);
                spill.prefix.clearAndFree(gpa);
            }
        } else {
            file.save(io, "", chunk, spill.total, many_lines);
        }
    }

    fn waitAbort(io: std.Io, abort: *Latch) void {
        _ = abort.wait(io, .none);
    }

    fn abortStart(self: *DetachedProcess, io: std.Io) Jobs.Outcome {
        killGroup(self.signals, self.pid);
        self.output.close(io);
        self.call.end(io);
        return .{ .status = .{ .exited = 1 }, .incomplete = true, .command_event = true };
    }

    fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
        const self: *DetachedProcess = @ptrCast(@alignCast(raw));
        const io = handle.io();
        var reader = io.concurrent(readAll, .{ self, handle }) catch return self.abortStart(io);
        var child = Spawned.childOf(self.pid);
        const Event = union(enum) {
            exited: std.process.Child.WaitError!std.process.Child.Term,
            stopped: void,
        };
        var ev_buf: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(io, &ev_buf);
        defer select.cancelDiscard();
        select.concurrent(.exited, std.process.Child.wait, .{ &child, io }) catch {
            killGroup(self.signals, self.pid);
            _ = reader.cancel(io);
            return self.abortStart(io);
        };
        // ziglint-ignore: Z026
        select.concurrent(.stopped, waitAbort, .{ io, handle.abort() }) catch {};

        var term: ?(std.process.Child.WaitError!std.process.Child.Term) = null;
        while (term == null) {
            switch (select.await() catch break) {
                .exited => |got| term = got,
                .stopped => killGroup(self.signals, self.pid),
            }
        }
        // Any grandchildren that survived the command still belong to its group.
        killGroup(self.signals, self.pid);
        // ziglint-ignore: Z026
        self.drained.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        const incomplete = !reader.cancel(io);
        self.output.close(io);
        {
            const guard = self.spill.lock(io);
            defer guard.unlock(io);
            if (guard.value.file) |*file| file.close(io);
        }
        self.call.end(io);
        const status: Jobs.Status = if (handle.abort().isSet())
            .stopped
        else if (term) |got| if (got) |value| switch (value) {
            .exited => |code| .{ .exited = code },
            .signal => |signal| .{ .signal = @intCast(@backingInt(signal)) },
            else => .{ .exited = 1 },
        } else |_| .{ .exited = 1 } else .{ .exited = 1 };
        return .{ .status = status, .incomplete = incomplete, .command_event = true };
    }

    fn deinit(gpa: std.mem.Allocator, io: std.Io, raw: *anyopaque) void {
        const self: *DetachedProcess = @ptrCast(@alignCast(raw));
        if (self.spill.inner.file) |*file| file.deinit(gpa, io);
        self.spill.inner.prefix.deinit(gpa);
        gpa.destroy(self);
    }
};

fn handoffJob(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    handle: Jobs.Handle,
    command: []const u8,
    cwd: []const u8,
) !Output {
    const file: ?OutputFile = if (ctx.env.spill) |spill|
        try .init(arena, spill, ctx.call.call_id)
    else
        null;
    const spawned = try spawn(ctx, arena, command, cwd);
    const state = DetachedProcess.create(handle.gpa(), spawned, "", 0, file) catch |err| {
        killGroup(spawned.signals, spawned.pid);
        var child = spawned.child();
        child.kill(ctx.env.io);
        spawned.output.close(ctx.env.io);
        spawned.call.end(ctx.env.io);
        return err;
    };
    handle.handoff(.{
        .label = if (ctx.call.call_summary.len > 0) ctx.call.call_summary else command,
        .sandbox_call = spawned.call.id,
        .spill_fn = DetachedProcess.readSpill,
        .state = state,
        .run = DetachedProcess.run,
        .deinit = DetachedProcess.deinit,
    }) catch |err| {
        killGroup(spawned.signals, spawned.pid);
        var child = spawned.child();
        child.kill(ctx.env.io);
        spawned.output.close(ctx.env.io);
        spawned.call.end(ctx.env.io);
        DetachedProcess.deinit(handle.gpa(), ctx.env.io, state);
        return err;
    };
    return .{ .text = "" };
}

fn runCommand(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    command: []const u8,
    cwd: []const u8,
    timeout_seconds: i64,
) !Output {
    const spawned = try spawn(ctx, arena, command, cwd);
    const pid = spawned.pid;
    const stdout = spawned.output;
    // Both go to the jobs when the command moves to the background.
    var handed = false;
    defer if (!handed) stdout.close(ctx.env.io);
    defer if (!handed) spawned.call.end(ctx.env.io);
    var child = spawned.child();
    defer if (!handed and child.id != null) {
        child.kill(ctx.env.io);
    };

    const start = std.Io.Clock.awake.now(ctx.env.io);
    var tail: Tail = .{
        .buffer = try arena.alloc(u8, 2 * tools.max_output_bytes),
        .context = if (ctx.call.output != null) &ctx else null,
        .scratch = if (ctx.call.output != null)
            try arena.alloc(u8, 2 * 2 * tools.max_output_bytes)
        else
            &.{},
        .file = if (ctx.env.spill) |spill| try .init(arena, spill, ctx.call.call_id) else null,
    };
    defer if (tail.file) |*file| file.close(ctx.env.io);
    const timeout: std.Io.Timeout = .{
        .duration = .{
            .raw = .fromSeconds(timeout_seconds),
            .clock = .awake,
        },
    };

    const Done = union(enum) {
        output: std.Io.File.Reader.Error!void,
        exited: std.process.Child.WaitError!std.process.Child.Term,
        stop: Killed,
        grace: std.Io.Cancelable!void,
        detach: bool,
    };
    var done_buffer: [5]Done = undefined;
    var select: std.Io.Select(Done) = .init(ctx.env.io, &done_buffer);
    defer select.cancelDiscard();
    var read: ?std.Io.File.Reader.Error!void = null;
    var exited: ?std.process.Child.WaitError!std.process.Child.Term = null;
    var waiting = false;
    var killed: Killed = .none;
    var graced = false;
    // Canceling a wait loses the child unreaped, so an error kills the group
    // and lets the wait finish.
    errdefer if (!handed and exited == null) {
        killGroup(spawned.signals, pid);
        if (waiting) {
            while (select.await()) |done| {
                if (done == .exited) {
                    break;
                }
            } else |_| {}
        }
    };
    const can_detach = if (ctx.runtime) |rt| rt.hasJobs() else false;
    try select.concurrent(.output, Tail.fill, .{ &tail, ctx.env.io, stdout });
    try select.concurrent(.stop, waitForStop, .{ ctx.env.io, ctx.call.abort, ctx.call.stopped, timeout });
    try select.concurrent(.exited, std.process.Child.wait, .{ &child, ctx.env.io });
    waiting = true;
    const detach_latch = if (ctx.turn) |turn| turn.detach else null;
    if (detach_latch) |detach| {
        if (can_detach) try select.concurrent(.detach, waitForDetach, .{ ctx.env.io, detach });
    }

    // A background job can hold the pipe open after the command exits, so the
    // read ends a short time after the exit, or at a stop.
    while (exited == null or (read == null and killed == .none and !graced)) {
        switch (try select.await()) {
            .output => |result| read = result,
            .exited => |result| {
                exited = result;
                if (read == null) {
                    try select.concurrent(
                        .grace,
                        std.Io.sleep,
                        .{ ctx.env.io, .fromMilliseconds(200), .awake },
                    );
                }
            },
            .stop => |why| if (exited == null) {
                killed = why;
                killGroup(spawned.signals, pid);
            } else {
                graced = true;
            },
            .grace => graced = true,
            .detach => |moved| if (moved and exited == null and can_detach) break,
        }
    }

    // A wait that won the race with the background action already reaped the child.
    while (select.cancel()) |pending| switch (pending) {
        .exited => |result| if (result != error.Canceled) {
            exited = result;
        },
        .output => |result| if (result != error.Canceled) {
            read = result;
        },
        else => {},
    };

    waiting = false;
    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.env.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    if (exited == null) {
        child = spawned.child();
        const seen = tail.buffer[tail.length -| tools.max_output_bytes..tail.length];
        if (tail.file) |*file| {
            if (std.mem.countScalar(u8, tail.buffer[0..tail.length], '\n') > tools.max_output_lines) {
                file.save(ctx.env.io, tail.buffer[0..tail.length], "", tail.total, true);
            }
        }
        const spilled = if (tail.file) |*file| try file.spilled(arena, tail.total) else null;
        const jobs_lease = (if (ctx.runtime) |rt| rt.acquireJobs() else null) orelse {
            killGroup(spawned.signals, pid);
            // ziglint-ignore: Z026 -- best-effort reap after killing process group
            _ = child.wait(ctx.env.io) catch {};
            handed = true;
            return invalid(ctx.detail(), "background jobs are not available here");
        };
        defer jobs_lease.release();
        const id = DetachedProcess.start(
            jobs_lease.jobs,
            ctx.env.metadata.agent_id orelse "",
            ctx.call.call_id,
            if (ctx.call.call_summary.len > 0) ctx.call.call_summary else command,
            spawned,
            seen,
            tail.total,
            start,
            tail.file,
        ) catch |err| switch (err) {
            error.TooManyJobs => {
                killGroup(spawned.signals, pid);
                // ziglint-ignore: Z026
                _ = child.wait(ctx.env.io) catch {};
                handed = true;
                return invalid(ctx.detail(), "cannot move command to background: maximum running jobs reached");
            },
            else => |e| return e,
        };
        tail.file = null;
        handed = true;
        const status = try arena.print(
            "[moved to the background as job {d} after {d:.2}s; read more with job__output]",
            .{ id, seconds },
        );
        const held = tools.content.partialEnd(seen);
        const shaped = try shape(
            arena,
            seen[0 .. seen.len - held],
            tail.total - held,
            &.{},
            status,
            spilled,
        );
        return .{
            .text = shaped.text,
            .output = shaped.output,
            .omitted = shaped.omitted,
            .job = .{ .id = id, .state = .started },
            .file = if (spilled) |file| if (file.failure == null) file.path else null else null,
            .file_bytes = if (spilled) |file| file.bytes else 0,
            .file_total = if (spilled) |file| file.total else 0,
        };
    }
    const term = try exited.?;
    if (read) |result| {
        try result;
    }

    const code: u32 = switch (term) {
        .exited => |value| value,
        .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
        else => 1,
    };
    const ended = switch (killed) {
        .aborted => try arena.print("[aborted by user, elapsed {d:.2}s]", .{seconds}),
        .stopped => try arena.print("[stopped by user, elapsed {d:.2}s]", .{seconds}),
        .timed_out => try arena.print(
            "[timed out after {d}s, killed, elapsed {d:.2}s]",
            .{ timeout_seconds, seconds },
        ),
        .none => try arena.print(
            "[exit code {d}, elapsed {d:.2}s{s}]",
            .{ code, seconds, if (read == null) Jobs.incomplete_note else "" },
        ),
    };
    const watch = if (ctx.env.sandbox) |limits| limits.watch else null;
    const shown = tail.buffer[tail.length -| tools.max_output_bytes..tail.length];
    // What a command prints when the sandbox denies it something.
    const expected = std.mem.find(u8, shown, "Operation not permitted") != null;
    const denied = if (watch) |found| try found.take(arena, spawned.call.id, expected) else &.{};
    const lines = try explain(ctx.env, arena, denied);
    var shaped = try shape(arena, shown, tail.total, lines, ended, null);
    // Lines that the text left out of a short output are all in the buffer.
    if (tail.file) |*file| {
        if (shaped.omitted > 0) {
            file.save(ctx.env.io, tail.buffer[0..tail.length], "", tail.total, true);
        }
    }

    const spilled = if (tail.file) |*file|
        try file.spilled(arena, tail.total)
    else
        null;

    if (spilled != null) {
        shaped = try shape(arena, shown, tail.total, lines, ended, spilled);
    }

    return .{
        .text = shaped.text,
        .rest = if (tail.context != null) try tail.rest(arena, shaped.notes) else null,
        .is_error = killed != .none,
        .output = shaped.output,
        .omitted = shaped.omitted,
        .denied = lines,
        .file = if (spilled) |file| if (file.failure == null) file.path else null else null,
        .file_bytes = if (spilled) |file| file.bytes else 0,
        .file_total = if (spilled) |file| file.total else 0,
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

/// Sets the abort flag of `dir` once the command has created the file `started`.
fn abortWhenStarted(dir: *tools.TestDir) void {
    const io = dir.tmp.io;
    for (0..3000) |_| {
        if (dir.tmp.dir.access(io, "started", .{})) |_| break else |_| {}
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return;
    }
    dir.abort.set(io);
}

fn stopAfter(io: std.Io, stopped: *Latch, abort: *Latch, ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    stopped.set(io);
    abort.set(io);
}

fn detachAfter(io: std.Io, detach: *Latch, ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    detach.set(io);
}

test "stop action kills command process group and reports it in result" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var stopped: Latch = .{};
    dir.stopped = &stopped;

    const start = std.Io.Clock.awake.now(testing.io);
    var stopper = try testing.io.concurrent(stopAfter, .{ testing.io, &stopped, &dir.abort, 300 });
    defer stopper.await(testing.io);
    const result = bash(&dir, "echo before; sleep 30 & wait", 60);
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    try testing.expect(result.is_error);
    try testing.expectStringStartsWith(result.text, "before\n");
    _ = try expectStatus(result.text, "[stopped by user, elapsed ");
    try testing.expectEqualStrings(
        "stopped",
        try tools.content.plain(dir.arena(), result.summary),
    );
    try testing.expectEqual(tools.content.Role.warning, result.summary[0].style.role);
}

/// Checks the bash status line shape `PREFIX<seconds>s]` and returns the seconds.
fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    const last = it.first();
    try testing.expectStringStartsWith(last, prefix);
    try testing.expectStringEndsWith(last, "s]");
    return std.fmt.parseFloat(f64, last[prefix.len .. last.len - 2]);
}

test "a command gets the session, the model and the thinking level of its call" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("JIG_SESSION_ID", "outer");
    try environ.put("JIG_MODEL", "outer/model");
    try environ.put("JIG_THINKING", "max");
    try environ.put(sandbox.call_variable, "99");
    dir.environ = .{ .block = try environ.createPosixBlock(dir.arena(), .{}) };
    const shown = "printf '%s|%s|%s|%s' \"${JIG_SESSION_ID-none}\" \"${JIG_MODEL-none}\" \"${JIG_THINKING-none}\" " ++
        "\"${JIG_CALL-none}\"";

    dir.metadata = .{ .session = "s-1", .model = "fake/wide", .thinking = "high" };
    try testing.expectStringStartsWith(bash(&dir, shown, 10).text, "s-1|fake/wide|high|none\n");

    dir.metadata = .{ .model = "fake/plain" };
    try testing.expectStringStartsWith(bash(&dir, shown, 10).text, "none|fake/plain|none|none\n");

    dir.metadata = .{};
    try testing.expectStringStartsWith(bash(&dir, shown, 10).text, "none|none|none|none\n");
}

/// Joins the output that a call shows while it runs.
const Shown = struct {
    text: std.ArrayList(u8) = .empty,

    fn output(self: *Shown) tools.Output {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, _: []const u8, text: []const u8) void {
        const self: *Shown = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.text.appendSlice(testing.allocator, text) catch {};
    }
};

test "bash shows the whole lines of its output while it runs, cleaned as its result is" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var shown: Shown = .{};
    defer shown.text.deinit(testing.allocator);
    dir.output = shown.output();

    _ = dir.call("bash", .{ .command = "printf 'one\\ntwo\\n'; printf three" });
    try testing.expectEqualStrings("one\ntwo\n", shown.text.items);

    shown.text.clearRetainingCapacity();
    _ = dir.call("bash", .{ .command = "printf '\\033[31mred\\033[0m\\na\\rb\\n'" });
    try testing.expectEqualStrings("red\nb\n", shown.text.items);
}

fn spillTo(dir: *tools.TestDir) !void {
    dir.call_id = "call/1";
    dir.spill = .{
        .dir = dir.tmp.dir,
        .sub_path = "session/output",
        .path = try std.Io.Dir.path.join(dir.arena(), &.{ dir.root, "session/output" }),
    };
}

/// The output of `seq 1 count`.
fn seqText(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (1..count + 1) |number| try text.print(arena, "{d}\n", .{number});
    return text.items;
}

test "bash keeps all of a long output in a file that its text names" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    try spillTo(&dir);
    const path = try std.Io.Dir.path.join(arena, &.{ dir.spill.?.path, "call_1.txt" });

    const expected = try seqText(arena, 15000);
    const long = bash(&dir, "seq 1 15000", 10);
    try testing.expect(!long.is_error);
    try testing.expectEqualStrings(expected, try dir.read("session/output/call_1.txt"));
    const note = try arena.print(", last 2000 lines kept; all output is in {s}]\n13001\n", .{path});
    try testing.expect(std.mem.find(u8, long.text, note) != null);
    try testing.expect(
        std.mem.find(
            u8,
            long.details_json,
            try arena.print("\"file\":\"{s}\",\"file_bytes\":{d}", .{ path, expected.len }),
        ) != null,
    );
    const shown = long.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, shown, try arena.print("all output: {s}\n13001\n", .{path})) != null);

    // More lines than the text keeps, in fewer bytes.
    try dir.tmp.dir.deleteFile(testing.io, "session/output/call_1.txt");
    const lines = bash(&dir, "seq 1 3000", 10);
    try testing.expect(std.mem.find(u8, lines.text, "; all output is in ") != null);
    try testing.expectEqualStrings(try seqText(arena, 3000), try dir.read("session/output/call_1.txt"));

    const short = bash(&dir, "seq 1 3", 10);
    try testing.expect(std.mem.find(u8, short.details_json, "\"file\"") == null);
    try testing.expect(std.mem.find(u8, short.text, "output is in") == null);
}

test "the file of a long output keeps its first bytes up to a cap" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    try spillTo(&dir);
    dir.spill.?.max_bytes = 1000;

    const expected = try seqText(arena, 15000);
    const result = bash(&dir, "seq 1 15000", 10);
    try testing.expectEqualStrings(expected[0..1000], try dir.read("session/output/call_1.txt"));
    const note = try arena.print(
        "; the first 1000 bytes of {s} is in {s}/call_1.txt]",
        .{ try tools.sizeText(arena, expected.len), dir.spill.?.path },
    );
    try testing.expect(std.mem.find(u8, result.text, note) != null);
    const shown = result.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, shown, "first 1000 bytes: ") != null);
}

test "a file of a long output that fails leaves the text without a file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    try spillTo(&dir);
    _ = try dir.write("session", "a file, not a directory");

    const result = bash(&dir, "seq 1 15000", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.find(u8, result.text, ", last 2000 lines kept; the output file failed: ") != null);
    try testing.expect(std.mem.find(u8, result.details_json, "\"file\"") == null);
}

test "bash shows all of a long output while it runs" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var shown: Shown = .{};
    defer shown.text.deinit(testing.allocator);
    dir.output = shown.output();

    _ = dir.call("bash", .{ .command = "seq 1 40000" });
    const expected = try seqText(dir.arena(), 40000);
    try testing.expectEqual(expected.len, shown.text.items.len);
    try testing.expectEqualStrings(expected, shown.text.items);
}

test "bash reports a zero exit code and shows the output without its status line when expanded" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "echo hi", 10);
    try testing.expect(!result.is_error);
    try testing.expectStringStartsWith(result.text, "hi\n[exit code 0, elapsed ");
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expectEqual(0, result.summary.len);
    try testing.expectEqualStrings("hi\n", result.body[0].bundle.plain().?);
    try testing.expectStringStartsWith(result.details_json, "{\"output\":\"hi\\n\",\"code\":0,\"elapsed\":");
    try tools.expectStoredOnce(dir.arena(), result);
}

test "bash returns soon after the command exits while a background job keeps the output open" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 5 & echo started", 10);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expectStringStartsWith(result.text, "started\n[exit code 0, elapsed ");
    try testing.expectStringEndsWith(result.text, "; output may be incomplete]");
    try testing.expect(wall < 2.0);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "exit 3", 10);
    try testing.expect(!result.is_error);
    try testing.expectStringStartsWith(result.details_json, "{\"output\":\"\",\"code\":3,\"elapsed\":");
    _ = try expectStatus(result.text, "[exit code 3, elapsed ");
    try testing.expectEqualStrings(
        "exit 3",
        try tools.content.plain(dir.arena(), result.summary),
    );
    try testing.expectEqual(tools.content.Role.err, result.summary[0].style.role);
}

test "bash merges stderr into the output in order, including a syntax error on the first line" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const merged = bash(&dir, "echo out; echo err 1>&2; echo out2", 10);
    try testing.expect(!merged.is_error);
    try testing.expectStringStartsWith(merged.text, "out\nerr\nout2\n[exit code 0, elapsed ");

    const syntax = bash(&dir, "if then", 10);
    try testing.expect(std.mem.find(u8, syntax.text, "syntax error") != null);
}

test "bash runs the command as the leader of a new process group" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "python3 -c 'import os; print(os.getpgid(0))'; echo $$", 10);
    try testing.expect(!result.is_error);
    var lines = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings(lines.next().?, lines.next().?);
}

test "bash removes terminal escape sequences from the output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(
        &dir,
        "printf '\\033[1;31mred\\033[0m \\033]0;title\\007\\033]8;;http://x\\033\\\\link\\033]8;;\\033\\\\ " ++
            "\\033(Bdone\\n'",
        10,
    );
    try testing.expect(!result.is_error);
    try testing.expectStringStartsWith(result.text, "red link done\n[exit code 0, elapsed ");
}

test "bash keeps the last lines of a long output and says how much it dropped" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "seq 1 3000", 20);
    try testing.expect(!result.is_error);
    var it = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings("[3893 earlier bytes omitted, last 2000 lines kept]", it.next().?);
    try testing.expectEqualStrings("1001", it.next().?);
    try testing.expect(std.mem.find(u8, result.text, "\n3000\n[exit code 0, elapsed ") != null);

    const seg = result.body[0].bundle.segments().?;
    try testing.expectEqualStrings("3893 earlier bytes omitted\n", seg.slice(seg.runs[0]));
    try testing.expectEqual(tools.content.Role.muted, seg.runs[0].style.role);
    const shown = seg.text;
    try testing.expectStringEndsWith(shown, "\n2999\n3000\n");
    try testing.expect(std.mem.find(u8, shown, "[") == null);
}

test "a bash result shows its output from the data of the call, not from its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shown = try renderResult(
        arena,
        "text\n[exit code 0, elapsed 1.00s]",
        .{ .output = "out\n", .code = 0, .elapsed = 1 },
    );
    try testing.expectEqual(1, shown.body[0].bundle.entries.len);
    try testing.expectEqualStrings("out\n", shown.body[0].bundle.plain().?);
}

test "bash keeps a tail of one long line without newlines and says how much it dropped" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "awk 'BEGIN{for(i=0;i<200000;i++)printf \"x\"}'", 20);
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    const marker = "[148800 earlier bytes omitted]\n";
    try testing.expectStringStartsWith(result.text, marker);
    const output = result.text[marker.len..std.mem.findScalarLast(u8, result.text, '\n').?];
    try testing.expectEqual(tools.max_output_bytes, output.len);
    try testing.expectEqual(output.len, std.mem.countScalar(u8, output, 'x'));
}

test "bash keeps only the text after the last carriage return of each line" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "printf 'a\\rb\\r\\nprogress 10%%\\rprogress 100%%\\nend\\n'", 10);
    try testing.expectStringStartsWith(result.text, "b\nprogress 100%\nend\n[exit code 0, elapsed ");
}

test "bash reports a command killed by a signal as 128 plus the signal" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "kill -TERM $$", 10);
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 143, elapsed ");
}

test "bash runs in the requested cwd" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const sub = try dir.path("sub");
    _ = try dir.write("sub/keep.txt", "x");

    const in_sub = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = sub });
    try testing.expect(!in_sub.is_error);
    try testing.expectStringStartsWith(in_sub.text, sub);
}

test "bash reports a missing cwd as an error" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const missing = try dir.path("nope");

    const result = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = missing });
    try testing.expect(result.is_error);
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: FileNotFound", .{missing}),
        result.text,
    );
}

test "bash accepts a cwd relative to the working directory" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    _ = try dir.write("sub/keep.txt", "x");
    const relative = try dir.relative("sub");

    const result = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = relative });
    try testing.expect(!result.is_error);
    try testing.expectStringStartsWith(result.text, dir.root);
}

test "bash elapsed time is measured" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = bash(&dir, "sleep 0.15", 10);
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.1);
    try testing.expect(elapsed <= 5.0);

    try testing.expectEqual(0, result.summary.len);
}

const Stopped = struct {
    dir: tools.TestDir,
    result: tools.Result = undefined,

    fn run(self: *Stopped, command: []const u8, timeout: u32) void {
        self.result = bash(&self.dir, command, timeout);
    }
};

/// Returns whether `pid` is alive (excluding zombies, which container PID 1 may
/// never reap).
fn running(io: std.Io, pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch return false;
    if (builtin.os.tag != .linux) {
        return true;
    }
    var path_buffer: [32]u8 = undefined;
    var stat_buffer: [512]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
    const stat = std.Io.Dir.cwd().readFile(io, path, &stat_buffer) catch return false;
    const state = std.mem.findScalarLast(u8, stat, ')') orelse return true;
    return state + 2 >= stat.len or stat[state + 2] != 'Z';
}

test "a timeout or an interrupt stops the command, its children and a held output" {
    const commands = [_][]const u8{
        "touch started; sleep 30",
        "exec >&- 2>&-; touch started; sleep 30",
        "touch started; yes",
        "sleep 30 & echo $! > child.pid; touch started; wait",
        "perl -e 'setpgrp(0, 0); open(F, \">holder.pid\"); print F $$; close F; " ++
            "open(S, \">started\"); close S; sleep 30' & wait",
    };
    var runs: [2 * commands.len]Stopped = undefined;
    var ready: usize = 0;
    defer for (runs[0..ready]) |*each| each.dir.deinit();
    for (&runs) |*each| {
        each.* = .{ .dir = try tools.TestDir.init(testing.io) };
        ready += 1;
    }

    const started = std.Io.Clock.awake.now(testing.io);
    var group: std.Io.Group = .init;
    defer group.cancel(testing.io);
    for (&runs, 0..) |*run, index| {
        const interrupt = index >= commands.len;
        const command = commands[index % commands.len];
        if (interrupt) {
            try group.concurrent(testing.io, abortWhenStarted, .{&run.dir});
            try group.concurrent(testing.io, Stopped.run, .{ run, command, 60 });
        } else {
            try group.concurrent(testing.io, Stopped.run, .{ run, command, 1 });
        }
    }
    try group.await(testing.io);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;
    defer for (&runs) |*run| {
        const text = run.dir.read("holder.pid") catch continue;
        const pid = std.fmt.parseInt(std.posix.pid_t, text, 10) catch continue;
        std.posix.kill(pid, .KILL) catch {};
    };
    try testing.expect(wall < 5.0);

    for (&runs, 0..) |*run, index| {
        const interrupt = index >= commands.len;
        try testing.expect(run.result.is_error);
        _ = try expectStatus(
            run.result.text,
            if (interrupt) "[aborted by user, elapsed " else "[timed out after 1s, killed, elapsed ",
        );
        try testing.expectEqualStrings(
            if (interrupt) "aborted" else "timed out",
            try tools.content.plain(run.dir.arena(), run.result.summary),
        );
        try testing.expectEqual(tools.content.Role.warning, run.result.summary[0].style.role);
        try testing.expect(
            std.mem.find(
                u8,
                run.result.details_json,
                if (interrupt) ",\"killed\":\"aborted\"," else ",\"killed\":\"timed_out\",",
            ) != null,
        );

        if (index % commands.len != 3) {
            continue;
        }
        const text = try run.dir.read("child.pid");
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
        var gone = false;
        for (0..40) |_| {
            if (!running(testing.io, pid)) {
                gone = true;
                break;
            }
            // ziglint-ignore: Z026
            std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
        }
        try testing.expect(gone);
    }
}

/// The command, with the directory when it is not the one of the session.
/// Open, the command shows in bold after a `$`.
pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    const command = args.command.value;
    var spans: std.ArrayList(tools.content.Span) = .empty;
    var notes: std.ArrayList(u8) = .empty;
    try spans.append(arena, .{ .text = command });
    if (args.cwd) |given| {
        const cwd = std.mem.trimEnd(u8, given.value, "/");
        const here = cwd.len == 0 or
            std.mem.eql(u8, cwd, ".") or
            std.mem.eql(u8, cwd, std.mem.trimEnd(u8, ctx.cwd, "/"));
        if (!here) {
            const note = try arena.print("in {s}", .{ctx.path(cwd)});
            try spans.append(arena, .{
                .text = try arena.print("  {s}", .{note}),
                .style = .{ .role = .muted },
            });
            try notes.appendSlice(arena, note);
        }
    }
    if (ctx.background) {
        try spans.append(arena, .{ .text = "  in the background", .style = .{ .role = .muted } });
        if (notes.items.len > 0) try notes.appendSlice(arena, "  ");
        try notes.appendSlice(arena, "in the background");
    }
    var parts: std.ArrayList(tools.content.Part) = .empty;
    try parts.append(arena, try tools.content.textPart(arena, "text/x-shellscript", command));
    if (notes.items.len > 0) {
        const muted = try tools.content.role(arena, notes.items, .muted);
        if (try tools.content.segmentsPart(arena, muted)) |part| try parts.append(arena, part);
    }
    return .{
        .summary = spans.items,
        .body = parts.items,
    };
}

/// Formats the collapsed summary (non-zero exit or stop reason)
/// and expanded body (output, omission note and sandbox denials).
pub fn renderResult(
    arena: std.mem.Allocator,
    _: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    const body = if (data.body) |rich| rich else blk: {
        const spans = try outputOf(arena, data);
        break :blk try tools.content.segmentsBody(arena, spans);
    };
    if (data.job) |id| {
        const active = data.running orelse
            return .{
                .summary = try tools.content.role(
                    arena,
                    try arena.print("job {d}", .{id}),
                    .muted,
                ),
                .body = body,
            };
        const summary = if (active)
            try tools.content.role(arena, "running", .muted)
        else if (data.signal) |signal|
            try tools.content.role(
                arena,
                try arena.print("signal {d}", .{signal}),
                .warning,
            )
        else if (data.killed == .stopped)
            try tools.content.role(arena, "stopped", .warning)
        else
            try tools.content.role(
                arena,
                try arena.print("exit {d}", .{data.code orelse 0}),
                if (data.code orelse 0 == 0) .muted else .err,
            );
        return .{ .summary = summary, .body = body };
    }
    const summary: tools.content.Content = if (data.killed) |killed| switch (killed) {
        .aborted => try tools.content.role(arena, "aborted", .warning),
        .stopped => try tools.content.role(arena, "stopped", .warning),
        .timed_out => try tools.content.role(arena, "timed out", .warning),
    } else if (data.code == 0)
        &.{}
    else
        try tools.content.role(arena, try arena.print("exit {d}", .{data.code orelse 1}), .err);
    return .{ .summary = summary, .body = body };
}

fn outputOf(arena: std.mem.Allocator, data: Data) std.mem.Allocator.Error!tools.content.Content {
    var spans: std.ArrayList(tools.content.Span) = .empty;
    if (data.omitted) |bytes| {
        const text = try arena.print("{d} earlier bytes omitted\n", .{bytes});
        try spans.append(arena, .{ .text = text, .style = .{ .role = .muted } });
    }
    if (data.file) |path| {
        const text = if (data.file_total != null)
            try arena.print("first {s}: {s}\n", .{
                try tools.sizeText(arena, data.file_bytes orelse 0),
                path,
            })
        else
            try arena.print("all output: {s}\n", .{path});
        try spans.append(arena, .{ .text = text, .style = .{ .role = .muted } });
    }
    const output = data.output orelse "";
    if (output.len > 0) try spans.append(arena, .{ .text = output });
    for (data.denied orelse &.{}, 0..) |line, index| {
        const gap = index == 0 and output.len > 0 and output[output.len - 1] != '\n';
        const text = try std.mem.concat(arena, u8, &.{ if (gap) "\n" else "", line, "\n" });
        try spans.append(arena, .{ .text = text, .style = .{ .role = .warning } });
    }
    return spans.items;
}

test "bash runs its command inside the sandbox" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var dir: tools.TestDir = try .init(io);
    defer dir.deinit();
    const arena = dir.arena();
    const exe = try helpers.builtJig(arena, io);
    _ = try dir.write("open/fixed/keep.txt", "kept");
    _ = try dir.write("closed/keep.txt", "kept");
    _ = try dir.write("secret/s.txt", "TOPSECRET");
    _ = try dir.write("secret/output/o.txt", "LONG OUTPUT");

    var problems: std.ArrayList([]const u8) = .empty;
    const readable = try std.Io.Dir.path.join(arena, &.{ dir.root, "secret/output" });
    const policy = try sandbox.build(arena, io, &.{.{
        .write = .{ .allow = &.{ "open", "/dev" }, .deny = &.{"open/fixed"} },
        .read = .{ .deny = &.{"secret"} },
        .network = .none,
    }}, .{ .cwd = dir.root, .readable = &.{readable} }, &problems);
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = policy,
        .launcher = exe,
        .profile = try policy.profile(arena),
    };
    dir.sandbox = &limits;

    const result = bash(&dir,
        \\echo a > open/a.txt
        \\echo b > closed/b.txt
        \\echo c > open/fixed/c.txt
        \\cat secret/s.txt
        \\cat secret/output/o.txt
        \\echo w > secret/output/w.txt
        \\mv open moved
        \\echo end > /dev/null && echo "args: $0 $#"
    , 20);
    try testing.expect(!result.is_error);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expectEqualStrings("a\n", try dir.read("open/a.txt"));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(io, "closed/b.txt", .{}));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(io, "open/fixed/c.txt", .{}));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(io, "secret/output/w.txt", .{}));
    try testing.expect(std.mem.find(u8, result.text, "TOPSECRET") == null);
    try testing.expect(std.mem.find(u8, result.text, "LONG OUTPUT") != null);
    try testing.expectEqual(5, std.mem.count(u8, result.text, "Operation not permitted"));
    // The command line of the command holds the shell and the script, and no profile.
    try testing.expect(std.mem.find(u8, result.text, "args: /") != null);
    try testing.expect(std.mem.find(u8, result.text, "bash 0\n") != null);
    try testing.expect(std.mem.find(u8, result.text, "version 1") == null);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
}

test "a sandboxed command signals its own children and no process outside" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var dir: tools.TestDir = try .init(io);
    defer dir.deinit();
    const arena = dir.arena();
    const exe = try helpers.builtJig(arena, io);
    const policy: sandbox.Policy = .{};
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = policy,
        .launcher = exe,
        .profile = try policy.profile(arena),
    };
    dir.sandbox = &limits;
    var outside = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" } });
    defer outside.kill(io);

    const command = try arena.print(
        \\kill -0 {d} || echo outside blocked
        \\sleep 30 & kill $! && echo child killed
    , .{outside.id.?});
    const result = bash(&dir, command, 20);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(std.mem.find(u8, result.text, "outside blocked") != null);
    try testing.expect(std.mem.find(u8, result.text, "child killed") != null);
}

test "bash result reports sandbox denials and which command is allowed" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var dir: tools.TestDir = try .init(io);
    defer dir.deinit();
    const arena = dir.arena();
    const exe = try helpers.builtJig(arena, io);
    _ = try dir.write("secret/s.txt", "x");

    var problems: std.ArrayList([]const u8) = .empty;
    const policy = try sandbox.build(arena, io, &.{.{
        .write = .{ .allow = &.{"open"} },
        .read = .{ .deny = &.{"secret"} },
    }}, .{ .cwd = dir.root }, &problems);
    const Hints = struct {
        fn may(
            _: *anyopaque,
            a: std.mem.Allocator,
            _: ?sandbox.Places,
            access: sandbox.Access,
            path: []const u8,
        ) std.mem.Allocator.Error![]const []const u8 {
            if (access == .write and std.mem.endsWith(u8, path, "/closed")) {
                return a.dupe([]const u8, &.{"jj"});
            }

            return &.{};
        }
    };
    const watch = try denials.Watch.start(testing.allocator, io);
    defer watch.stop();
    var calls: sandbox.Calls = .{};
    var limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = policy,
        .launcher = exe,
        .profile = try policy.profile(arena),
        .watch = watch,
        .calls = &calls,
    };
    limits.hints = .{ .ctx = &limits, .may = Hints.may };
    dir.sandbox = &limits;
    // The system log can miss a denial in the first moments of the watch.
    for (0..50) |_| {
        if (std.mem.find(u8, bash(&dir, "touch warm", 20).text, "sandbox denied") != null) {
            break;
        }
    } else {
        return error.TestNoDenialRecorded;
    }

    const result = bash(&dir, "touch closed; cat secret/s.txt; true", 20);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(
        std.mem.find(u8, result.text, "[sandbox denied a write to closed by touch; jj may write there]\n") != null,
    );
    try testing.expect(
        std.mem.find(u8, result.text, "[sandbox denied a read of secret/s.txt by cat]\n") != null,
    );
    // The noise of every process stays out.
    try testing.expect(std.mem.find(u8, result.text, "/dev/") == null);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    const seg = result.body[0].bundle.segments().?;
    const shown = seg.text;
    try testing.expect(
        std.mem.find(u8, shown, "\nsandbox denied a read of secret/s.txt by cat\n") != null,
    );
    try testing.expect(std.mem.find(u8, shown, "[") == null);
    try testing.expectEqual(
        tools.content.Role.warning,
        seg.runs[seg.runs.len - 1].style.role,
    );

    // Each call gets only its own denials.
    const clean_result = bash(&dir, "echo ok", 20);
    try testing.expect(std.mem.find(u8, clean_result.text, "sandbox denied") == null);
}

test "explain formats process-exec denials as running" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env: tools.Env = .{ .io = testing.io, .environ = .empty };
    const lines = try explain(env, arena, &.{.{
        .process = "bash",
        .operation = "process-exec",
        .target = "/usr/bin/curl",
    }});
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqualStrings("sandbox denied running /usr/bin/curl by bash", lines[0]);
}

test "explain names the process that a denied signal was for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const env: tools.Env = .{ .io = testing.io, .environ = .empty };
    const lines = try explain(env, arena_state.allocator(), &.{.{
        .process = "bash",
        .operation = "signal",
        .target = "others [sleep(12)] signum:15",
    }});
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings("sandbox denied a signal to sleep(12) by bash", lines[0]);
}

test "bash says why a command did not start when the sandbox profile is bad" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    const exe = try helpers.builtJig(arena, testing.io);
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = .{},
        .launcher = exe,
        .profile = "(version 1)(nonsense)",
    };
    dir.sandbox = &limits;

    const result = bash(&dir, "echo ran", 20);
    try testing.expect(std.mem.find(u8, result.text, "ran") == null);
    try testing.expect(std.mem.find(u8, result.text, "jig: cannot apply the sandbox") != null);
    _ = try expectStatus(result.text, "[exit code 126, elapsed ");
}

fn sleepMs(io: std.Io, ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

test "background bash returns job immediately and streams incremental output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;

    const start = std.Io.Clock.awake.now(testing.io);
    const started = dir.call(
        "bash",
        .{ .command = "echo one; sleep 0.5; echo two", .cwd = dir.root, .background = true },
    );
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 400 * std.time.ns_per_ms);
    try testing.expect(!started.is_error);
    try testing.expect(std.mem.find(u8, started.text, "job 1") != null);
    try testing.expectEqualStrings(
        "job 1",
        try tools.content.plain(dir.arena(), started.summary),
    );
    try testing.expectEqual(tools.content.Role.muted, started.summary[0].style.role);
    try testing.expectEqualStrings("{\"job\":1}", started.details_json);

    for (0..200) |_| {
        if (jobs.running() == 0) {
            break;
        }
        sleepMs(testing.io, 10);
    }
    const first = dir.call("job__output", .{ .id = 1 });
    try testing.expect(!first.is_error);
    try testing.expectStringStartsWith(first.text, "one\ntwo\n");
    try testing.expect(std.mem.find(u8, first.text, "[job 1 ended with exit code 0") != null);
    try testing.expect(std.mem.find(u8, first.text, "output may be incomplete") == null);
    try testing.expectEqualStrings(
        "{\"output\":\"one\\ntwo\\n\",\"code\":0,\"job\":1,\"running\":false}",
        first.details_json,
    );
    const again = dir.call("job__output", .{ .id = 1 });
    try testing.expectStringStartsWith(again.text, "[job 1 ended with exit code 0");
    const shown = (try dir.registry.renderCall(dir.arena(), .{}, "job__output", "{\"id\":1}")).?;
    try testing.expectEqualStrings("job 1", try tools.content.plain(dir.arena(), shown.summary));
}

test "failed job startup reaps the command without publishing a job" {
    const Reap = struct {
        threadlocal var pid: ?std.posix.pid_t = null;
        threadlocal var inner: *const std.Io.VTable = undefined;

        fn kill(userdata: ?*anyopaque, child: *std.process.Child) void {
            pid = child.id;
            inner.childKill(userdata, child);
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    Reap.inner = testing.io.vtable;
    var vtable = testing.io.vtable.*;
    vtable.childKill = Reap.kill;
    var ctx = dir.context();
    ctx.env.io.vtable = &vtable;
    var detach: Latch = .{};
    ctx.turn = .{ .detach = &detach };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var jobs: Jobs = .init(testing.allocator, threaded.io());
    defer jobs.deinit();
    ctx.runtime.?.direct_jobs = &jobs;
    Reap.pid = null;
    detach.set(ctx.env.io);
    const result = runCommand(ctx, dir.arena(), "exec sleep 30", dir.root, 60);
    try testing.expectError(error.ConcurrencyUnavailable, result);
    try testing.expect((try jobs.statusOf(dir.arena(), "", 1)) == null);
    var status: c_int = undefined;
    const pid = Reap.pid orelse return error.ChildNotReaped;
    try testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.c.W.NOHANG)));
}

test "a job finishes when its leader exits but another writer holds the pipe open" {
    const JobEnds = struct {
        io: std.Io,
        done: std.Io.Event = .unset,
        incomplete: bool = false,

        const Self = @This();

        fn send(
            ctx: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: u32,
            text: []const u8,
            _: tools.content.Body,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.incomplete = std.mem.find(u8, text, "output may be incomplete") != null;
            self.done.set(self.io);
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var ends: JobEnds = .{ .io = testing.io };
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    jobs.listen(.{ .ctx = &ends, .send = JobEnds.send });

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const output: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    const writer: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer writer.close(testing.io);
    var handed = false;
    defer if (!handed) output.close(testing.io);
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "echo one" },
        .pgid = 0,
        .stdout = .{ .file = writer },
    });
    defer if (!handed) child.kill(testing.io);
    const id = try DetachedProcess.start(
        &jobs,
        "",
        "",
        "echo one",
        .{ .pid = child.id.?, .output = output, .call = .{}, .signals = .os },
        "",
        0,
        std.Io.Clock.awake.now(testing.io),
        null,
    );
    handed = true;

    try ends.done.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try testing.expect(ends.incomplete);
    // A job counts as running until its end report is delivered.
    jobs.listen(null);
    try testing.expectEqual(0, jobs.running());
    const result = dir.call("job__output", .{ .id = id });
    try testing.expectStringStartsWith(result.text, "one\n");
    try testing.expect(std.mem.find(u8, result.text, "output may be incomplete") != null);
}

test "job stop terminates job and marks output as stopped" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;

    _ = dir.call("bash", .{ .command = "sleep 30", .cwd = dir.root, .background = true });
    const stopped = dir.call("job__stop", .{ .id = 1 });
    try testing.expect(!stopped.is_error);
    try testing.expectEqualStrings("stopped job 1", stopped.text);
    try testing.expectEqualStrings("{\"killed\":\"stopped\",\"job\":1,\"running\":false}", stopped.details_json);
    // The job ends once its command is gone, which a busy machine can take a while for.
    var out = dir.call("job__output", .{ .id = 1 });
    for (0..1000) |_| {
        if (std.mem.find(u8, out.text, "[job 1 was stopped after") != null) break;
        sleepMs(testing.io, 10);
        out = dir.call("job__output", .{ .id = 1 });
    }
    try testing.expect(std.mem.find(u8, out.text, "[job 1 was stopped after") != null);
    try testing.expectEqualStrings("job 1 is not running", dir.call("job__stop", .{ .id = 1 }).text);
}

test "a bash call runs until its command or job ends" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    var problems: std.ArrayList([]const u8) = .empty;
    const arena = dir.arena();
    var calls: sandbox.Calls = .{};
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(arena, testing.io, &.{}, .{ .cwd = dir.root }, &problems),
        .calls = &calls,
    };
    dir.sandbox = &limits;

    _ = dir.call("bash", .{ .command = "true", .cwd = dir.root });
    try testing.expectEqual(0, calls.running(testing.io));
    _ = dir.call("bash", .{ .command = "sleep 30", .cwd = dir.root, .background = true });
    for (0..200) |_| {
        if (calls.running(testing.io) == 1) break;
        sleepMs(testing.io, 10);
    }
    try testing.expectEqual(1, calls.running(testing.io));
    _ = dir.call("job__stop", .{ .id = 1 });
    for (0..1000) |_| {
        if (calls.running(testing.io) == 0) break;
        sleepMs(testing.io, 10);
    }
    try testing.expectEqual(0, calls.running(testing.io));
}

test "the background action moves a running command into a job, with the output so far" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    var detach: Latch = .{};
    dir.detach = &detach;

    var mover = try testing.io.concurrent(detachAfter, .{ testing.io, &detach, 200 });
    defer mover.await(testing.io);
    const start = std.Io.Clock.awake.now(testing.io);
    const moved = bash(&dir, "printf 'a\\n\\342\\202'; sleep 0.8; printf '\\254b\\n'", 30);
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 700 * std.time.ns_per_ms);
    try testing.expect(!moved.is_error);
    try testing.expectStringStartsWith(moved.text, "a\n[moved to the background as job 1");
    try testing.expectEqualStrings("{\"output\":\"a\\n\",\"job\":1}", moved.details_json);

    for (0..200) |_| {
        if (jobs.running() == 0) {
            break;
        }
        sleepMs(testing.io, 10);
    }
    const out = dir.call("job__output", .{ .id = 1 });
    try testing.expectStringStartsWith(out.text, "\u{20AC}b\n[job 1 ended with exit code 0");
}

test "a command in the background keeps all of its long output in a file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    var detach: Latch = .{};
    dir.detach = &detach;
    try spillTo(&dir);

    const Trigger = struct {
        io: std.Io,
        detach: *Latch,
        seen: usize = 0,
        sent: bool = false,

        const Self = @This();

        fn send(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.seen += text.len;
            if (!self.sent and self.seen > tools.max_output_bytes) {
                self.sent = true;
                self.detach.set(self.io);
            }
        }
    };
    var trigger: Trigger = .{ .io = testing.io, .detach = &detach };
    dir.output = .{ .ctx = &trigger, .send = Trigger.send };
    const moved = bash(&dir, "seq 1 20000; while [ ! -f go ]; do sleep 0.02; done; seq 20001 40000", 30);
    dir.output = null;
    try testing.expect(std.mem.find(u8, moved.text, "[moved to the background as job 1") != null);
    try testing.expect(std.mem.find(u8, moved.text, "; all output is in ") != null);
    _ = try dir.write("go", "");
    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(testing.io, 10);
    }
    try testing.expectEqualStrings(try seqText(arena, 40000), try dir.read("session/output/call_1.txt"));
    const out = dir.call("job__output", .{ .id = 1 });
    try testing.expect(std.mem.find(u8, out.text, "; all output is in ") != null);

    // A command that starts in the background has a file once its output is long,
    // and a capped file still reports "first ..." on small later job reads.
    dir.call_id = "call/2";
    dir.spill.?.max_bytes = 1000;
    _ = dir.call("bash", .{ .command = "seq 1 15000", .background = true, .cwd = dir.root });
    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(testing.io, 10);
    }
    const expected_path_2 = try std.Io.Dir.path.join(arena, &.{ dir.spill.?.path, "call_2.txt" });
    const expected_note_2 = try arena.print("first 1000 bytes: {s}", .{expected_path_2});
    const capped = dir.call("job__output", .{ .id = 2 });
    const capped_shown = capped.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, capped_shown, expected_note_2) != null);
    const tail_read = dir.call("job__output", .{ .id = 2 });
    const tail_shown = tail_read.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, tail_shown, expected_note_2) != null);
    try testing.expectEqual(@as(usize, 1000), (try dir.read("session/output/call_2.txt")).len);
}

test "background bash handoff spills output after CallState.arena is freed" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;

    var spill_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const spill_dir = spill_arena.allocator();
    const spill_path = try dir.path("session/output");
    var abort: Latch = .{};
    const args_json = try std.json.Stringify.valueAlloc(
        spill_dir,
        .{ .command = "seq 1 15000", .background = true, .cwd = dir.root },
        .{},
    );
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .spill = .{
                .dir = dir.tmp.dir,
                .sub_path = try spill_dir.dupe(u8, "session/output"),
                .path = try spill_dir.dupe(u8, spill_path),
                .max_bytes = 1000,
            },
        },
        .call = .{
            .abort = &abort,
            .call_id = try spill_dir.dupe(u8, "call/handoff"),
            .call_summary = try spill_dir.dupe(u8, "seq 1 15000"),
        },
        .runtime = .{ .direct_jobs = &jobs },
    };
    const bash_tool = dir.registry.find("bash").?;
    const job_id = try jobs.startCall(ctx, bash_tool, args_json);
    // Free all caller-owned buffers immediately; CallState.arena also frees on handoff.
    spill_arena.deinit();

    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(testing.io, 10);
    }
    const expected_path = try std.Io.Dir.path.join(dir.arena(), &.{ spill_path, "call_handoff.txt" });
    const expected_note = try dir.arena().print("first 1000 bytes: {s}", .{expected_path});
    const out = dir.call("job__output", .{ .id = job_id });
    const shown = out.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, shown, expected_note) != null);
    try testing.expectEqual(@as(usize, 1000), (try dir.read("session/output/call_handoff.txt")).len);
}

test "a job reads again the start of a character that the output before it ends with" {
    const JobEnds = struct {
        io: std.Io,
        done: std.Io.Event = .unset,

        const Self = @This();

        fn send(
            ctx: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: u32,
            _: []const u8,
            _: tools.content.Body,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.done.set(self.io);
        }
    };
    var ends: JobEnds = .{ .io = testing.io };
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.listen(.{ .ctx = &ends, .send = JobEnds.send });

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const output: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    const writer: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    var handed = false;
    defer if (!handed) output.close(testing.io);
    try writer.writeStreamingAll(testing.io, "\xacb");
    var child = std.process.spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", ":" }, .pgid = 0 }) catch |err| {
        writer.close(testing.io);
        return err;
    };
    defer if (!handed) child.kill(testing.io);
    const started = std.Io.Clock.awake.now(testing.io);
    const id = try DetachedProcess.start(
        &jobs,
        "",
        "",
        "true",
        .{ .pid = child.id.?, .output = output, .call = .{}, .signals = .os },
        "a\xe2\x82",
        3,
        started,
        null,
    );
    handed = true;
    writer.close(testing.io);

    try ends.done.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const report = (try jobs.read(arena.allocator(), "", id)).?;
    try testing.expectEqualStrings("\u{20AC}b", report.text);
    try testing.expectEqual(0, report.omitted);
}

test "bash requires only command and defaults to working directory" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const result = dir.callJson("bash", "{\"command\":\"pwd\"}");
    try testing.expect(!result.is_error);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const here = buffer[0..try std.process.currentPath(testing.io, &buffer)];
    try testing.expectStringStartsWith(result.text, here);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
}

test "bash and job__output validate arguments and require a Jobs instance" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "bash", "{\"cwd\":\".\",\"timeout\":5}", "invalid arguments for bash: missing command" },
        .{ "job__output", "{}", "invalid arguments for job__output: missing id" },
        .{
            "bash",
            "{\"command\":\"true\",\"cwd\":\".\",\"background\":true}",
            "background jobs are not available here",
        },
        .{ "job__output", "{\"id\":1}", "background jobs are not available here" },
    };
    for (cases) |case| {
        const result = dir.callJson(case[0], case[1]);
        errdefer std.debug.print("{s}: {s}\n", .{ case[1], result.text });
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(case[2], result.text);
    }

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    try testing.expectEqualStrings("there is no job 9", dir.call("job__output", .{ .id = 9 }).text);
}

test "Jobs.deinit kills running jobs and reports each completion once" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const JobEnds = struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        lines: std.ArrayList([]const u8) = .empty,

        const Self = @This();

        fn send(
            ctx: *anyopaque,
            _: []const u8,
            _: []const u8,
            id: u32,
            text: []const u8,
            _: tools.content.Body,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = id;
            const copy = testing.allocator.dupe(u8, text) catch return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.lines.append(testing.allocator, copy) catch testing.allocator.free(copy);
        }
    };
    var ends: JobEnds = .{ .io = testing.io };
    defer {
        for (ends.lines.items) |line| testing.allocator.free(line);
        ends.lines.deinit(testing.allocator);
    }
    var jobs: Jobs = .init(testing.allocator, testing.io);
    var jobs_deinited = false;
    defer if (!jobs_deinited) jobs.deinit();
    jobs.listen(.{ .ctx = &ends, .send = JobEnds.send });
    dir.jobs = &jobs;

    _ = dir.call("bash", .{ .command = "true", .cwd = dir.root, .background = true });
    _ = dir.call("bash", .{ .command = "echo $$ > pid; exec sleep 30", .cwd = dir.root, .background = true });
    for (0..200) |_| {
        if (jobs.running() == 1) {
            if (dir.read("pid")) |text| {
                if (std.mem.trim(u8, text, "\n").len > 0) {
                    break;
                }
            } else |_| {}
        }
        sleepMs(testing.io, 10);
    }
    try testing.expectEqual(1, jobs.running());
    jobs.deinit();
    jobs_deinited = true;
    try testing.expectEqual(2, ends.lines.items.len);
    try testing.expectStringStartsWith(ends.lines.items[0], "job 1 (`true`) ended with exit code 0");
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, try dir.read("pid"), "\n"), 10);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "bash renderCall emits a bash code part and keeps cwd and background notes muted outside it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shown = try renderCall(arena, .{ .cwd = "/repo", .background = true }, .{
        .command = .{ .value = "if true; then echo hi; fi" },
        .cwd = .{ .value = "/repo/sub" },
    });
    try testing.expectEqual(@as(usize, 2), shown.body.len);
    try testing.expectEqual(null, shown.body[0].file);
    const command = shown.body[0].bundle.get("text/x-shellscript") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("if true; then echo hi; fi", command.text);

    const notes = shown.body[1].bundle.segments() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("in sub  in the background", notes.text);
    try testing.expectEqual(tools.content.Role.muted, notes.runs[0].style.role);
}

test "background bash end events include short output inline and truncate long output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const Capture = struct {
        io: std.Io,
        lock: std.Io.Mutex = .init,
        done: std.Io.Event = .unset,
        lines: std.ArrayList([]const u8) = .empty,
        expected: usize = 0,

        const Self = @This();

        fn send(
            ctx: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: u32,
            text: []const u8,
            _: tools.content.Body,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            // ziglint-ignore: Z026
            self.lines.append(testing.allocator, testing.allocator.dupe(u8, text) catch return) catch {};
            if (self.lines.items.len >= self.expected) self.done.set(self.io);
        }
    };
    var cap: Capture = .{ .io = testing.io, .expected = 2 };
    defer {
        for (cap.lines.items) |line| testing.allocator.free(line);
        cap.lines.deinit(testing.allocator);
    }
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.listen(.{ .ctx = &cap, .send = Capture.send });
    dir.jobs = &jobs;

    _ = dir.call("bash", .{ .command = "echo short-bash-output", .cwd = dir.root, .background = true });
    _ = dir.call(
        "bash",
        .{
            .command = "awk 'BEGIN { for (i = 1; i <= 200; i++) printf \"line-%03d-zzzzzzzzzzzz\\n\", i }'",
            .cwd = dir.root,
            .background = true,
        },
    );
    cap.done.waitUncancelable(testing.io);

    var saw_short = false;
    var saw_long = false;
    for (cap.lines.items) |line| {
        if (std.mem.find(u8, line, "job 1 (`echo short-bash-output`) ended with exit code 0") != null) {
            saw_short = true;
            try testing.expectStringEndsWith(line, "\n\nshort-bash-output");
            try testing.expect(std.mem.find(u8, line, "omitted") == null);
            try testing.expect(std.mem.find(u8, line, "truncated") == null);
        }
        if (std.mem.find(u8, line, "job 2 (") != null) {
            saw_long = true;
            const marker = "\n\n[earlier output omitted; use job__output to read more]\n\n";
            const pos = std.mem.find(u8, line, marker) orelse return error.TestUnexpectedResult;
            const body = line[pos + marker.len ..];
            try testing.expectStringStartsWith(body, "line-");
            try testing.expectStringEndsWith(body, "line-200-zzzzzzzzzzzz");
            try testing.expect(std.mem.find(u8, body, "line-001-") == null);
            try testing.expect(body.len <= 2048);
        }
    }
    try testing.expect(saw_short);
    try testing.expect(saw_long);

    // Full output of job 2 is still readable via `job__output`.
    const full = dir.call("job__output", .{ .id = 2 });
    try testing.expect(!full.is_error);
    try testing.expect(std.mem.find(u8, full.text, "line-001-zzzzzzzzzzzz") != null);
    try testing.expect(std.mem.find(u8, full.text, "line-200-zzzzzzzzzzzz") != null);
}

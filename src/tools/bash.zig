const std = @import("std");
const builtin = @import("builtin");
const tools = @import("../tools.zig");
const Latch = @import("../Latch.zig");
const schema = @import("schema.zig");
const sandbox = @import("../sandbox.zig");
const denials = @import("../denials.zig");
const Jobs = @import("job.zig").Jobs;
const Registry = @import("../registry.zig").Registry;
const OutputFile = @import("bash/OutputFile.zig");
const helpers = @import("../testing.zig");

pub const definition = .{
    .name = "bash",
    .description = "Run a command with bash. `cwd` defaults to the working directory and timeout to 120 seconds. " ++
        "Stdin is empty and stdout and stderr are merged. The process group is killed on timeout or on user " ++
        "interrupt. The result is the last 2000 lines or 50 KB of output, then a status line with the exit code and " ++
        "elapsed time. A non-zero exit code is a normal result, not an error. With `background=true` the command " ++
        "starts as a job and the call returns at once with its number.",
    .prompt = &.{
        "Use bash for commands. Commands run in cwd (default: session working directory).",
        "Bash commands are killed when their timeout expires (default: 120 seconds). Background commands have no " ++
            "timeout.",
        "Filter bash command output with tools like grep, head, tail, or sed to only keep relevant output in context.",
        "Commands get the session id, the model and the thinking level in `JIG_SESSION_ID`, `JIG_MODEL` and " ++
            "`JIG_THINKING`.",
    },
    .Args = Args,
    .execute = execute,
    .actions = &[_]tools.Action{
        .{ .name = "stop", .label = "Stop" },
        .{ .name = "background", .label = "Run in background" },
    },
};

/// Seconds that a command runs when the call sets no timeout.
const default_timeout = 120;

pub const Args = struct {
    command: schema.String(.{ .description = "The command to run with bash." }),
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

/// What `resultData` returns for a call. Fields that do not apply are null.
pub const Data = struct {
    output: ?[]const u8 = null,
    code: ?i32 = null,
    /// The signal that killed a job.
    signal: ?u32 = null,
    killed: ?Killed = null,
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
        .killed = if (output.details.killed == .none) null else output.details.killed,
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

fn nextAction(actions: *tools.Actions, io: std.Io) (error{Closed} || std.Io.Cancelable)!u8 {
    return actions.getOne(io);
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
        const cleaned = dropOverwritten(
            scratch.allocator(),
            stripEscapes(scratch.allocator(), unshown[0..end]) catch unreachable,
        ) catch unreachable;
        if (cleaned.len > 0) context.show(cleaned);
        tail.pending += end;
    }
};

pub const Spilled = OutputFile.Spilled;

fn waitForStop(io: std.Io, abort: *Latch, timeout: std.Io.Timeout) Killed {
    return if (abort.wait(io, timeout)) .aborted else .timed_out;
}

/// Removes terminal escape sequences: CSI, OSC and the other ESC sequences.
fn stripEscapes(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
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
fn dropOverwritten(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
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

fn lastLines(text: []const u8, max: usize) []const u8 {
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
) ![*:null]const ?[*:0]const u8 {
    const names = [_][]const u8{ "JIG_SESSION_ID", "JIG_MODEL", "JIG_THINKING" };
    const values = [_]?[]const u8{
        ctx.metadata.session,
        ctx.metadata.model,
        ctx.metadata.thinking,
    };
    const given = ctx.environ.block.slice;
    var out: std.ArrayList(?[*:0]const u8) = try .initCapacity(arena, given.len + names.len + 1);
    next: for (given) |entry| {
        const text = std.mem.span(entry.?);
        for (names ++ [_][]const u8{sandbox.call_variable}) |name| {
            if (std.mem.startsWith(u8, text, name) and
                std.mem.startsWith(u8, text[name.len..], "="))
            {
                continue :next;
            }
        }
        out.appendAssumeCapacity(entry);
    }
    for (names, values) |name, value| {
        const shown = value orelse continue;
        out.appendAssumeCapacity(try arena.printSentinel("{s}={s}", .{ name, shown }, 0));
    }
    if (call) |id| {
        out.appendAssumeCapacity(
            try arena.printSentinel("{s}={d}", .{ sandbox.call_variable, id }, 0),
        );
    }
    return (try out.toOwnedSliceSentinel(arena, null)).ptr;
}

/// Starts `bash -c command` as the leader of a new session, so it has no
/// controlling terminal and its pid is its process group id.
// std.process.spawn has no setsid option; replace this with std once it does.
fn spawnSession(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    command: []const u8,
    cwd: []const u8,
    output: std.posix.fd_t,
    call: u64,
) !std.posix.pid_t {
    const shell = try findBash(arena, ctx.io, ctx.environ.getPosix("PATH") orelse "/usr/bin:/bin");
    const script = try arena.dupeSentinel(u8, command, 0);
    var exe = shell;
    var argv_buffer: [4:null]?[*:0]const u8 = @splat(null);
    const launcher = if (ctx.sandbox) |limits| limits.launcher else null;
    if (launcher) |jig| {
        // Only the process that asks for a sandbox gets one, so jig asks and then becomes bash.
        exe = jig;
        argv_buffer = .{ sandbox.launcher_name, shell, "-c", script };
    } else {
        argv_buffer[0..3].* = .{ "bash", "-c", script };
    }
    const argv = &argv_buffer;
    const envp = try environOf(ctx, arena, if (launcher != null) call else null);
    var profile_text: []const u8 = "";
    if (launcher != null) {
        var tag_buffer: [denials.max_tag]u8 = undefined;
        const limits = ctx.sandbox.?;
        const pid = if (limits.watch) |watch| watch.pid else std.c.getpid();
        profile_text = try sandbox.tagged(
            arena,
            limits.profile,
            denials.tag(&tag_buffer, pid, call),
        );
    }
    var dir = std.Io.Dir.cwd().openDir(ctx.io, cwd, .{}) catch |err| {
        return tools.pathError(ctx, arena, cwd, err);
    };
    defer dir.close(ctx.io);
    const null_file = try std.Io.Dir.cwd().openFile(ctx.io, "/dev/null", .{});
    defer null_file.close(ctx.io);

    if (builtin.os.tag.isDarwin()) {
        return sandbox.spawnDarwin(ctx.io, .{
            .exe = exe,
            .argv = argv,
            .envp = envp,
            .dir = dir.handle,
            .stdin = null_file.handle,
            .stdout = output,
            .stderr = output,
            .profile = if (launcher != null) profile_text else null,
        });
    }

    // The launcher exists only on systems that take the branch above.
    std.debug.assert(launcher == null);
    const system = std.posix.system;
    // Closes when the child runs bash or fails, and so after setsid: until then
    // the pid is no process group, and a kill of the group would miss it.
    const started = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer std.Io.File.close(.{ .handle = started[0], .flags = .{ .nonblocking = false } }, ctx.io);
    const rc = system.fork();
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| {
            std.Io.File.close(.{ .handle = started[1], .flags = .{ .nonblocking = false } }, ctx.io);
            return std.posix.unexpectedErrno(err);
        },
    }
    if (rc != 0) {
        std.Io.File.close(.{ .handle = started[1], .flags = .{ .nonblocking = false } }, ctx.io);
        var byte: [1]u8 = undefined;
        while (true) {
            const got = system.read(started[0], &byte, 1);
            if (std.posix.errno(got) != .INTR) break;
        }
    }
    if (rc == 0) {
        // Only async-signal-safe calls between fork and exec.
        if (std.posix.errno(system.setsid()) == .SUCCESS and
            std.posix.errno(system.fchdir(dir.handle)) == .SUCCESS and
            std.posix.errno(system.dup2(null_file.handle, 0)) == .SUCCESS and
            std.posix.errno(system.dup2(output, 1)) == .SUCCESS and
            std.posix.errno(system.dup2(output, 2)) == .SUCCESS)
        {
            _ = system.execve(exe, argv, envp);
        }
        if (builtin.link_libc) {
            std.c._exit(127);
        } else {
            std.os.linux.exit_group(127);
        }
    }
    return @intCast(rc);
}

/// Fails the call with `text` as the reason.
pub fn invalid(ctx: tools.Context, text: []const u8) error{InvalidArguments} {
    if (ctx.detail) |slot| slot.* = text;
    return error.InvalidArguments;
}

/// The text for the model: the last lines of `data`, the end of `total`
/// bytes of output, with terminal escapes removed, then `status`.
pub const Shaped = struct {
    text: []const u8,
    /// The part of `text` that is output.
    output: []const u8,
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
    const output = try dropOverwritten(arena, try stripEscapes(arena, kept));
    var text: std.ArrayList(u8) = .empty;
    if (omitted > 0) {
        try text.print(arena, "[{d} earlier bytes omitted", .{omitted});
        if (kept.len < data.len) {
            try text.print(arena, ", last {d} lines kept", .{tools.max_output_lines});
        }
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
    const start = text.items.len;
    if (output.len > 0) {
        try text.print(arena, "{s}\n", .{output});
    }
    const end = if (output.len > 0) start + output.len + @intFromBool(newline) else start;
    for (denied) |line| try text.print(arena, "[{s}]\n", .{line});
    try text.appendSlice(arena, status);
    return .{ .text = text.items, .output = text.items[start..end], .omitted = omitted };
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const command = args.command.value;
    const cwd = try ctx.resolve(arena, if (args.cwd) |given| given.value else ".");
    if (ctx.background) {
        if (ctx.job) |job_handle| return handoffJob(ctx, arena, job_handle, command, cwd);
        const jobs = ctx.jobs orelse return invalid(ctx, "background jobs are not available here");
        return startJob(ctx, arena, jobs, command, cwd);
    }
    const timeout = if (args.timeout) |given| given.value else default_timeout;
    return runCommand(ctx, arena, command, cwd, timeout);
}

/// At most this many denials show, so that a command that is denied in a
/// loop does not fill the result.
const max_explained = 8;

/// A line for each thing that the sandbox denied.
pub fn explain(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    denied: []const denials.Denial,
) std.mem.Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const render: tools.RenderContext = .{ .cwd = if (ctx.sandbox) |limits| limits.cwd else "" };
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
        else
            denial.operation;
        const target = render.path(denial.target);
        var out: std.ArrayList(u8) = .empty;
        try out.print(
            arena,
            "sandbox denied {s}{s}{s} by {s}",
            .{ what, if (target.len == 0) "" else " ", target, denial.process },
        );
        const hints = if (ctx.sandbox) |limits| limits.hints else null;
        if (access != null and hints != null and denial.target.len > 0) {
            const names = try hints.?.may(hints.?.ctx, arena, ctx.sandbox.?.places, access.?, denial.target);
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

fn killGroup(pid: std.posix.pid_t) void {
    // ziglint-ignore: Z026
    std.posix.kill(-pid, .KILL) catch {};
}

/// A pipe for the output of a command: one for stdout and stderr keeps their
/// order and keeps all child output off the terminal.
const Spawned = struct {
    pid: std.posix.pid_t,
    output: std.Io.File,
    call: sandbox.Call,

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
    const calls = if (ctx.sandbox) |limits| limits.calls else null;
    const call: sandbox.Call = if (calls) |found|
        .{ .calls = found, .id = try found.start(ctx.io, ctx.sandbox, ctx.metadata.agent_id orelse "") }
    else
        .{};
    errdefer call.end(ctx.io);
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const output: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    errdefer output.close(ctx.io);
    const write_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer write_end.close(ctx.io);
    const pid = try spawnSession(ctx, arena, command, cwd, write_end.handle, call.id);
    return .{ .pid = pid, .output = output, .call = call };
}

const DetachedProcess = struct {
    pid: std.posix.pid_t,
    output: std.Io.File,
    call: sandbox.Call,
    drained: std.Io.Event = .unset,
    file_lock: std.Io.Mutex = .init,
    file: ?OutputFile = null,
    /// Keeps a copy of buffered output bytes until the spill file opens (for threshold spilling).
    prefix: std.ArrayList(u8) = .empty,
    lines: u64 = 0,
    total: u64 = 0,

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
            .lines = std.mem.countScalar(u8, seen, '\n'),
            .total = @max(total, seen.len),
        };
        if (file) |given| state.file = try given.dupe(gpa);
        errdefer if (state.file) |owned| {
            owned.spill.deinit(gpa);
            gpa.free(owned.name);
        };
        if (state.file != null and state.file.?.file == null) {
            try state.prefix.appendSlice(gpa, seen);
        }
        errdefer state.prefix.deinit(gpa);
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
        self.file_lock.lockUncancelable(io);
        defer self.file_lock.unlock(io);
        if (self.file) |*file| {
            return try file.spilled(arena, @max(total, self.total));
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
        self.file_lock.lockUncancelable(io);
        defer self.file_lock.unlock(io);
        self.lines += std.mem.countScalar(u8, chunk, '\n');
        self.total += chunk.len;
        const file = if (self.file) |*f| f else return;
        const many_lines = self.lines > tools.max_output_lines;
        if (file.file == null) {
            // ziglint-ignore: Z026
            self.prefix.appendSlice(gpa, chunk) catch {};
            if (many_lines or self.total > tools.max_output_bytes) {
                file.save(io, self.prefix.items, "", self.total, many_lines);
                self.prefix.clearAndFree(gpa);
            }
        } else {
            file.save(io, "", chunk, self.total, many_lines);
        }
    }

    fn waitAbort(io: std.Io, abort: *Latch) void {
        _ = abort.wait(io, .none);
    }

    fn abortStart(self: *DetachedProcess, io: std.Io) Jobs.Outcome {
        killGroup(self.pid);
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
            killGroup(self.pid);
            _ = reader.cancel(io);
            return self.abortStart(io);
        };
        // ziglint-ignore: Z026
        select.concurrent(.stopped, waitAbort, .{ io, handle.abort() }) catch {};

        var term: ?(std.process.Child.WaitError!std.process.Child.Term) = null;
        while (term == null) {
            switch (select.await() catch break) {
                .exited => |got| term = got,
                .stopped => killGroup(self.pid),
            }
        }
        // Any grandchildren that survived the command still belong to its group.
        killGroup(self.pid);
        // ziglint-ignore: Z026
        self.drained.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        const incomplete = !reader.cancel(io);
        self.output.close(io);
        if (self.file) |*file| {
            self.file_lock.lockUncancelable(io);
            defer self.file_lock.unlock(io);
            file.close(io);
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
        if (self.file) |*file| file.deinit(gpa, io);
        self.prefix.deinit(gpa);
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
    const file: ?OutputFile = if (ctx.spill) |spill|
        try .init(arena, spill, ctx.call_id)
    else
        null;
    const spawned = try spawn(ctx, arena, command, cwd);
    const state = DetachedProcess.create(handle.gpa(), spawned, "", 0, file) catch |err| {
        killGroup(spawned.pid);
        var child = spawned.child();
        child.kill(ctx.io);
        spawned.output.close(ctx.io);
        spawned.call.end(ctx.io);
        return err;
    };
    handle.handoff(.{
        .label = if (ctx.call_summary.len > 0) ctx.call_summary else command,
        .sandbox_call = spawned.call.id,
        .spill_fn = DetachedProcess.readSpill,
        .state = state,
        .run = DetachedProcess.run,
        .deinit = DetachedProcess.deinit,
    }) catch |err| {
        killGroup(spawned.pid);
        var child = spawned.child();
        child.kill(ctx.io);
        spawned.output.close(ctx.io);
        spawned.call.end(ctx.io);
        DetachedProcess.deinit(handle.gpa(), ctx.io, state);
        return err;
    };
    return .{ .text = "" };
}

fn startJob(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    jobs: *Jobs,
    command: []const u8,
    cwd: []const u8,
) !Output {
    const file: ?OutputFile = if (ctx.spill) |spill|
        try .init(arena, spill, ctx.call_id)
    else
        null;
    const spawned = try spawn(ctx, arena, command, cwd);
    const id = DetachedProcess.start(
        jobs,
        ctx.metadata.agent_id orelse "",
        ctx.call_id,
        if (ctx.call_summary.len > 0) ctx.call_summary else command,
        spawned,
        "",
        0,
        std.Io.Clock.awake.now(ctx.io),
        file,
    ) catch |err| {
        killGroup(spawned.pid);
        var child = spawned.child();
        child.kill(ctx.io);
        spawned.output.close(ctx.io);
        spawned.call.end(ctx.io);
        return switch (err) {
            error.JobsDisabled => invalid(ctx, "background jobs are disabled (jig.limits.jobs is 0)"),
            error.JobsFull => invalid(
                ctx,
                try arena.print(
                    "too many background jobs: jig.limits.jobs allows {d} per agent, and all are still running",
                    .{jobs.max_per_agent orelse 0},
                ),
            ),
            else => err,
        };
    };
    return .{
        .text = try arena.print(
            "[started job {d} in the background; read or stop it with the job tool]",
            .{id},
        ),
        .job = .{ .id = id, .state = .started },
    };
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
    defer if (!handed) stdout.close(ctx.io);
    defer if (!handed) spawned.call.end(ctx.io);
    var child = spawned.child();
    defer if (!handed and child.id != null) {
        child.kill(ctx.io);
    };

    const start = std.Io.Clock.awake.now(ctx.io);
    var tail: Tail = .{
        .buffer = try arena.alloc(u8, 2 * tools.max_output_bytes),
        .context = if (ctx.output != null) &ctx else null,
        .scratch = if (ctx.output != null)
            try arena.alloc(u8, 2 * 2 * tools.max_output_bytes)
        else
            &.{},
        .file = if (ctx.spill) |spill| try .init(arena, spill, ctx.call_id) else null,
    };
    defer if (tail.file) |*file| file.close(ctx.io);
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
        action: (error{Closed} || std.Io.Cancelable)!u8,
    };
    var done_buffer: [5]Done = undefined;
    var select: std.Io.Select(Done) = .init(ctx.io, &done_buffer);
    defer select.cancelDiscard();
    var read: ?std.Io.File.Reader.Error!void = null;
    var exited: ?std.process.Child.WaitError!std.process.Child.Term = null;
    var waiting = false;
    var killed: Killed = .none;
    var graced = false;
    // Canceling a wait loses the child unreaped, so an error kills the group
    // and lets the wait finish.
    errdefer if (!handed and exited == null) {
        std.posix.kill(-pid, .KILL) catch {};
        if (waiting) {
            while (select.await()) |done| {
                if (done == .exited) {
                    break;
                }
            } else |_| {}
        }
    };
    try select.concurrent(.output, Tail.fill, .{ &tail, ctx.io, stdout });
    try select.concurrent(.stop, waitForStop, .{ ctx.io, ctx.abort, timeout });
    try select.concurrent(.exited, std.process.Child.wait, .{ &child, ctx.io });
    waiting = true;
    if (ctx.actions) |actions| try select.concurrent(.action, nextAction, .{ actions, ctx.io });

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
                        .{ ctx.io, .fromMilliseconds(200), .awake },
                    );
                }
            },
            .stop => |why| if (exited == null) {
                killed = why;
                killGroup(pid);
            } else {
                graced = true;
            },
            .grace => graced = true,
            .action => |got| {
                const index = got catch continue;
                const name = if (index < definition.actions.len)
                    definition.actions[index].name
                else
                    "";
                if (std.mem.eql(u8, name, "stop") and exited == null) {
                    killed = .stopped;
                    killGroup(pid);
                } else if (std.mem.eql(u8, name, "background") and exited == null and ctx.jobs != null) {
                    break;
                } else {
                    try select.concurrent(.action, nextAction, .{ ctx.actions.?, ctx.io });
                }
            },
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
    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    if (exited == null) {
        child = spawned.child();
        const seen = tail.buffer[tail.length -| tools.max_output_bytes..tail.length];
        if (tail.file) |*file| {
            if (std.mem.countScalar(u8, tail.buffer[0..tail.length], '\n') > tools.max_output_lines) {
                file.save(ctx.io, tail.buffer[0..tail.length], "", tail.total, true);
            }
        }
        const spilled = if (tail.file) |*file| try file.spilled(arena, tail.total) else null;
        const id = try DetachedProcess.start(
            ctx.jobs.?,
            ctx.metadata.agent_id orelse "",
            ctx.call_id,
            if (ctx.call_summary.len > 0) ctx.call_summary else command,
            spawned,
            seen,
            tail.total,
            start,
            tail.file,
        );
        tail.file = null;
        handed = true;
        const status = try arena.print(
            "[moved to the background as job {d} after {d:.2}s; read more with the job tool]",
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
    const watch = if (ctx.sandbox) |limits| limits.watch else null;
    const shown = tail.buffer[tail.length -| tools.max_output_bytes..tail.length];
    // What a command prints when the sandbox denies it something.
    const expected = std.mem.find(u8, shown, "Operation not permitted") != null;
    const denied = if (watch) |found| try found.take(arena, spawned.call.id, expected) else &.{};
    const lines = try explain(ctx, arena, denied);
    var shaped = try shape(arena, shown, tail.total, lines, ended, null);
    // Lines that the text left out of a short output are all in the buffer.
    if (tail.file) |*file| {
        if (shaped.omitted > 0) {
            file.save(ctx.io, tail.buffer[0..tail.length], "", tail.total, true);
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

fn setFlagAfter(flag: *Latch, ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    flag.set(testing.io);
}

fn actionAfter(actions: *tools.Actions, index: u8, ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    // ziglint-ignore: Z026
    actions.putOneUncancelable(testing.io, index) catch {};
}

fn actionIndex(name: []const u8) u8 {
    for (definition.actions, 0..) |action, index| {
        if (std.mem.eql(u8, action.name, name)) return @intCast(index);
    }
    unreachable;
}

test "stop action kills command process group and reports it in result" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var buffer: [4]u8 = undefined;
    var actions: tools.Actions = .init(&buffer);
    dir.actions = &actions;

    const start = std.Io.Clock.awake.now(testing.io);
    var stopper = try testing.io.concurrent(actionAfter, .{ &actions, actionIndex("stop"), 300 });
    defer stopper.await(testing.io);
    const result = bash(&dir, "echo before; sleep 30 & wait", 60);
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "before\n"));
    const elapsed = try expectStatus(result.text, "[stopped by user, elapsed ");
    try testing.expectEqualStrings(
        try dir.arena().print("stopped after {d:.2}s", .{elapsed}),
        try tools.content.plain(dir.arena(), result.summary),
    );
    try testing.expectEqual(tools.content.Role.warning, result.summary[0].style.role);
}

/// Checks the bash status line shape `PREFIX<seconds>s]` and returns the seconds.
fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    const last = it.first();
    try testing.expect(std.mem.startsWith(u8, last, prefix));
    try testing.expect(std.mem.endsWith(u8, last, "s]"));
    return std.fmt.parseFloat(f64, last[prefix.len .. last.len - 2]);
}

test "a command gets the session, the model and the thinking level of its call" {
    var dir = try tools.TestDir.init();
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
    var dir = try tools.TestDir.init();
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

/// Gives `dir` a directory for long output, which the first file makes.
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
    var dir = try tools.TestDir.init();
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
    var dir = try tools.TestDir.init();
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
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    try spillTo(&dir);
    _ = try dir.write("session", "a file, not a directory");

    const result = bash(&dir, "seq 1 15000", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.find(u8, result.text, ", last 2000 lines kept; the output file failed: ") != null);
    try testing.expect(std.mem.find(u8, result.details_json, "\"file\"") == null);
}

test "bash shows all of a long output while it runs" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var shown: Shown = .{};
    defer shown.text.deinit(testing.allocator);
    dir.output = shown.output();

    _ = dir.call("bash", .{ .command = "seq 1 40000" });
    const expected = try seqText(dir.arena(), 40000);
    try testing.expectEqual(expected.len, shown.text.items.len);
    try testing.expect(std.mem.eql(u8, expected, shown.text.items));
}

test "bash reports a zero exit code and shows the output without its status line when expanded" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "echo hi", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "hi\n[exit code 0, elapsed "));
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expectStringEndsWith(try tools.content.plain(dir.arena(), result.summary), "s");
    try testing.expectEqual(tools.content.Role.muted, result.summary[0].style.role);
    try testing.expectEqualStrings("hi\n", result.body[0].bundle.segments().?.text);
    try testing.expect(std.mem.startsWith(u8, result.details_json, "{\"output\":\"hi\\n\",\"code\":0,\"elapsed\":"));
}

test "bash returns soon after the command exits while a background job keeps the output open" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const started = std.Io.Clock.awake.now(testing.io);
    const result = bash(&dir, "sleep 5 & echo started", 10);
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expectStringStartsWith(result.text, "started\n[exit code 0, elapsed ");
    try testing.expectStringEndsWith(result.text, "; output may be incomplete]");
    try testing.expect(wall < 2.0);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "exit 3", 10);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.details_json, "{\"output\":\"\",\"code\":3,\"elapsed\":"));
    const elapsed = try expectStatus(result.text, "[exit code 3, elapsed ");
    try testing.expectEqualStrings(
        try dir.arena().print("exit 3, {d:.2}s", .{elapsed}),
        try tools.content.plain(dir.arena(), result.summary),
    );
    try testing.expectEqual(tools.content.Role.err, result.summary[0].style.role);
}

test "bash merges stderr into the output in order, including a syntax error on the first line" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const merged = bash(&dir, "echo out; echo err 1>&2; echo out2", 10);
    try testing.expect(!merged.is_error);
    try testing.expectStringStartsWith(merged.text, "out\nerr\nout2\n[exit code 0, elapsed ");

    const syntax = bash(&dir, "if then", 10);
    try testing.expect(std.mem.find(u8, syntax.text, "syntax error") != null);
}

test "bash runs the command in a new session with no terminal" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "python3 -c 'import os; print(os.getsid(0))'; echo $$; exec 3</dev/tty || exit 9", 10);
    try testing.expect(!result.is_error);
    var lines = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings(lines.next().?, lines.next().?);
    _ = try expectStatus(result.text, "[exit code 9, elapsed ");
}

test "bash removes terminal escape sequences from the output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(
        &dir,
        "printf '\\033[1;31mred\\033[0m \\033]0;title\\007\\033]8;;http://x\\033\\\\link\\033]8;;\\033\\\\ " ++
            "\\033(Bdone\\n'",
        10,
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "red link done\n[exit code 0, elapsed "));
}

test "bash keeps the last lines of a long output and says how much it dropped" {
    var dir = try tools.TestDir.init();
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shown = try renderResult(
        arena,
        "text\n[exit code 0, elapsed 1.00s]",
        .{ .output = "out\n", .code = 0, .elapsed = 1 },
    );
    try testing.expectEqualStrings("out\n", shown.body[0].bundle.segments().?.text);
    try testing.expectEqualStrings("text\n[exit code 0, elapsed 1.00s]", shown.body[0].bundle.plain().?);
}

test "bash keeps a tail of one long line without newlines and says how much it dropped" {
    var dir = try tools.TestDir.init();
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
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "printf 'a\\rb\\r\\nprogress 10%%\\rprogress 100%%\\nend\\n'", 10);
    try testing.expectStringStartsWith(result.text, "b\nprogress 100%\nend\n[exit code 0, elapsed ");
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
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: FileNotFound", .{missing}),
        result.text,
    );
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

test "bash elapsed time is measured" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = bash(&dir, "sleep 0.15", 10);
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.1);
    try testing.expect(elapsed <= 5.0);

    const status = try dir.arena().print("{d:.2}s", .{elapsed});
    try testing.expectEqualStrings(status, try tools.content.plain(dir.arena(), result.summary));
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
fn running(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch return false;
    if (builtin.os.tag != .linux) {
        return true;
    }
    var path_buffer: [32]u8 = undefined;
    var stat_buffer: [512]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
    const stat = std.Io.Dir.cwd().readFile(testing.io, path, &stat_buffer) catch return false;
    const state = std.mem.findScalarLast(u8, stat, ')') orelse return true;
    return state + 2 >= stat.len or stat[state + 2] != 'Z';
}

test "a timeout or an interrupt stops the command, its children and a held output" {
    const commands = [_][]const u8{
        "sleep 30",
        "exec >&- 2>&-; sleep 30",
        "yes",
        "sleep 30 & echo $! > child.pid; wait",
        "perl -e 'setpgrp(0, 0); open(F, \">holder.pid\"); print F $$; close F; sleep 30' & wait",
    };
    var runs: [2 * commands.len]Stopped = undefined;
    var ready: usize = 0;
    defer for (runs[0..ready]) |*each| each.dir.deinit();
    for (&runs) |*each| {
        each.* = .{ .dir = try tools.TestDir.init() };
        ready += 1;
    }

    // Concurrent runs keep the test as long as one timeout.
    const started = std.Io.Clock.awake.now(testing.io);
    var group: std.Io.Group = .init;
    defer group.cancel(testing.io);
    for (&runs, 0..) |*run, index| {
        const interrupt = index >= commands.len;
        if (interrupt) {
            try group.concurrent(testing.io, setFlagAfter, .{ &run.dir.abort, 300 });
        }
        try group.concurrent(
            testing.io,
            Stopped.run,
            .{ run, commands[index % commands.len], if (interrupt) 60 else 1 },
        );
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
        try testing.expect(!run.result.is_error);
        const elapsed = try expectStatus(
            run.result.text,
            if (interrupt) "[aborted by user, elapsed " else "[timed out after 1s, killed, elapsed ",
        );
        const summary = try run.dir.arena().print(
            "{s} {d:.2}s",
            .{ if (interrupt) "aborted after" else "timed out after", elapsed },
        );
        try testing.expectEqualStrings(
            summary,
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
            if (!running(pid)) {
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
    const code_lines = try tools.content.codeLines(arena, command, null);
    try parts.append(
        arena,
        try tools.content.codePart(arena, .{ .language = "bash", .lines = code_lines }, command),
    );
    if (notes.items.len > 0) {
        const muted = try tools.content.role(arena, notes.items, .muted);
        if (try tools.content.segmentsPart(arena, muted, notes.items)) |part| try parts.append(arena, part);
    }
    return .{
        .summary = spans.items,
        .body = parts.items,
    };
}

/// Formats the collapsed summary (elapsed time, non-zero exit or stop reason)
/// and expanded body (output, omission note and sandbox denials).
pub fn renderResult(
    arena: std.mem.Allocator,
    text: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    const body = if (data.body) |rich| rich else blk: {
        const spans = try outputOf(arena, data);
        break :blk try tools.content.segmentsBody(arena, spans, if (text.len > 0) text else null);
    };
    if (data.job) |id| {
        const active = data.running orelse
            return .{
                .summary = try tools.content.role(
                    arena,
                    try arena.print("job {d}", .{id}),
                    .accent,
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
    const seconds = data.elapsed orelse 0;
    const summary = switch (data.killed orelse .none) {
        .aborted => try tools.content.role(
            arena,
            try arena.print("aborted after {d:.2}s", .{seconds}),
            .warning,
        ),
        .stopped => try tools.content.role(
            arena,
            try arena.print("stopped after {d:.2}s", .{seconds}),
            .warning,
        ),
        .timed_out => try tools.content.role(
            arena,
            try arena.print("timed out after {d:.2}s", .{seconds}),
            .warning,
        ),
        .none => if (data.code == 0)
            try tools.content.role(
                arena,
                try arena.print("{d:.2}s", .{seconds}),
                .muted,
            )
        else
            try tools.content.role(
                arena,
                try arena.print("exit {d}, {d:.2}s", .{ data.code orelse 1, seconds }),
                .err,
            ),
    };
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
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const io = testing.io;
    const exe = try helpers.builtJig(arena);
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

test "bash result reports sandbox denials and which command is allowed" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const io = testing.io;
    const exe = try helpers.builtJig(arena);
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
    const clean = bash(&dir, "echo ok", 20);
    try testing.expect(std.mem.find(u8, clean.text, "sandbox denied") == null);
}

test "explain formats process-exec denials as running" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var abort: Latch = .{};
    const ctx: tools.Context = .{ .io = testing.io, .environ = .empty, .abort = &abort };
    const lines = try explain(ctx, arena, &.{.{
        .process = "bash",
        .operation = "process-exec",
        .target = "/usr/bin/curl",
    }});
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqualStrings("sandbox denied running /usr/bin/curl by bash", lines[0]);
}

test "bash says why a command did not start when the sandbox profile is bad" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const exe = try helpers.builtJig(arena);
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

fn sleepMs(ms: u64) void {
    // ziglint-ignore: Z026
    std.Io.sleep(testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

test "background bash returns job immediately and streams incremental output" {
    var dir = try tools.TestDir.init();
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
    try testing.expectEqualStrings("{\"job\":1}", started.details_json);

    for (0..200) |_| {
        if (jobs.running() == 0) {
            break;
        }
        sleepMs(10);
    }
    const first = dir.call("job", .{ .action = "output", .id = 1 });
    try testing.expect(!first.is_error);
    try testing.expectStringStartsWith(first.text, "one\ntwo\n");
    try testing.expect(std.mem.find(u8, first.text, "[job 1 ended with exit code 0") != null);
    try testing.expect(std.mem.find(u8, first.text, "output may be incomplete") == null);
    try testing.expectEqualStrings(
        "{\"output\":\"one\\ntwo\\n\",\"code\":0,\"job\":1,\"running\":false}",
        first.details_json,
    );
    const again = dir.call("job", .{ .action = "output", .id = 1 });
    try testing.expectStringStartsWith(again.text, "[job 1 ended with exit code 0");
    const shown = (try dir.registry.renderCall(dir.arena(), .{}, "job", "{\"action\":\"output\",\"id\":1}")).?;
    try testing.expectEqualStrings("output of job 1", try tools.content.plain(dir.arena(), shown.summary));
}

test "failed job startup reaps the command without publishing a job" {
    const Reap = struct {
        threadlocal var pid: ?std.posix.pid_t = null;

        fn kill(userdata: ?*anyopaque, child: *std.process.Child) void {
            pid = child.id;
            testing.io.vtable.childKill(userdata, child);
        }
    };
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var vtable = testing.io.vtable.*;
    vtable.childKill = Reap.kill;
    var ctx = dir.context();
    ctx.io.vtable = &vtable;
    var buffer: [1]u8 = undefined;
    var actions: tools.Actions = .init(&buffer);
    ctx.actions = &actions;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var jobs: Jobs = .init(testing.allocator, threaded.io());
    defer jobs.deinit();
    ctx.jobs = &jobs;
    for ([_]bool{ false, true }) |move| {
        Reap.pid = null;
        if (move) try actions.putOne(ctx.io, actionIndex("background"));
        const result = if (move)
            runCommand(ctx, dir.arena(), "exec sleep 30", dir.root, 60)
        else
            startJob(ctx, dir.arena(), &jobs, "exec sleep 30", dir.root);
        try testing.expectError(error.ConcurrencyUnavailable, result);
        try testing.expect((try jobs.statusOf(dir.arena(), "", 1)) == null);
        var status: c_int = undefined;
        const pid = Reap.pid orelse return error.ChildNotReaped;
        try testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.c.W.NOHANG)));
    }
}

test "a job finishes when its leader exits but another writer holds the pipe open" {
    const JobEnds = struct {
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
            self.done.set(testing.io);
        }
    };
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var ends: JobEnds = .{};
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
        .{ .pid = child.id.?, .output = output, .call = .{} },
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
    const result = dir.call("job", .{ .action = "output", .id = id });
    try testing.expect(std.mem.startsWith(u8, result.text, "one\n"));
    try testing.expect(std.mem.find(u8, result.text, "output may be incomplete") != null);
}

test "job stop terminates job and marks output as stopped" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;

    _ = dir.call("bash", .{ .command = "sleep 30", .cwd = dir.root, .background = true });
    const stopped = dir.call("job", .{ .action = "stop", .id = 1 });
    try testing.expect(!stopped.is_error);
    try testing.expectEqualStrings("stopped job 1", stopped.text);
    try testing.expectEqualStrings("{\"killed\":\"stopped\",\"job\":1,\"running\":false}", stopped.details_json);
    // The job ends once its command is gone, which a busy machine can take a while for.
    var out = dir.call("job", .{ .action = "output", .id = 1 });
    for (0..1000) |_| {
        if (std.mem.find(u8, out.text, "[job 1 was stopped after") != null) break;
        sleepMs(10);
        out = dir.call("job", .{ .action = "output", .id = 1 });
    }
    try testing.expect(std.mem.find(u8, out.text, "[job 1 was stopped after") != null);
    try testing.expectEqualStrings("job 1 is not running", dir.call("job", .{ .action = "stop", .id = 1 }).text);
}

test "a bash call runs until its command or job ends" {
    var dir = try tools.TestDir.init();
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
        sleepMs(10);
    }
    try testing.expectEqual(1, calls.running(testing.io));
    _ = dir.call("job", .{ .action = "stop", .id = 1 });
    for (0..1000) |_| {
        if (calls.running(testing.io) == 0) break;
        sleepMs(10);
    }
    try testing.expectEqual(0, calls.running(testing.io));
}

test "the background action moves a running command into a job, with the output so far" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    var buffer: [4]u8 = undefined;
    var actions: tools.Actions = .init(&buffer);
    dir.actions = &actions;

    var mover = try testing.io.concurrent(actionAfter, .{ &actions, actionIndex("background"), 200 });
    defer mover.await(testing.io);
    const start = std.Io.Clock.awake.now(testing.io);
    const moved = bash(&dir, "printf 'a\\n\\342\\202'; sleep 0.8; printf '\\254b\\n'", 30);
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 700 * std.time.ns_per_ms);
    try testing.expect(!moved.is_error);
    try testing.expect(std.mem.startsWith(u8, moved.text, "a\n[moved to the background as job 1"));
    try testing.expectEqualStrings("{\"output\":\"a\\n\",\"job\":1}", moved.details_json);

    for (0..200) |_| {
        if (jobs.running() == 0) {
            break;
        }
        sleepMs(10);
    }
    const out = dir.call("job", .{ .action = "output", .id = 1 });
    try testing.expect(std.mem.startsWith(u8, out.text, "\u{20AC}b\n[job 1 ended with exit code 0"));
}

test "a command in the background keeps all of its long output in a file" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    dir.jobs = &jobs;
    var buffer: [4]u8 = undefined;
    var actions: tools.Actions = .init(&buffer);
    dir.actions = &actions;
    try spillTo(&dir);

    const Trigger = struct {
        actions: *tools.Actions,
        seen: usize = 0,
        sent: bool = false,

        const Self = @This();

        fn send(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.seen += text.len;
            if (!self.sent and self.seen > tools.max_output_bytes) {
                self.sent = true;
                // ziglint-ignore: Z026
                self.actions.putOneUncancelable(testing.io, actionIndex("background")) catch {};
            }
        }
    };
    var trigger: Trigger = .{ .actions = &actions };
    dir.output = .{ .ctx = &trigger, .send = Trigger.send };
    const moved = bash(&dir, "seq 1 20000; while [ ! -f go ]; do sleep 0.02; done; seq 20001 40000", 30);
    dir.output = null;
    try testing.expect(std.mem.find(u8, moved.text, "[moved to the background as job 1") != null);
    try testing.expect(std.mem.find(u8, moved.text, "; all output is in ") != null);
    _ = try dir.write("go", "");
    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(10);
    }
    try testing.expectEqualStrings(try seqText(arena, 40000), try dir.read("session/output/call_1.txt"));
    const out = dir.call("job", .{ .action = "output", .id = 1 });
    try testing.expect(std.mem.find(u8, out.text, "; all output is in ") != null);

    // A command that starts in the background has a file once its output is long,
    // and a capped file still reports "first ..." on small later job reads.
    dir.call_id = "call/2";
    dir.spill.?.max_bytes = 1000;
    _ = dir.call("bash", .{ .command = "seq 1 15000", .background = true, .cwd = dir.root });
    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(10);
    }
    const capped = dir.call("job", .{ .action = "output", .id = 2 });
    const capped_shown = capped.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, capped_shown, "first 1000 bytes: ") != null);
    const tail_read = dir.call("job", .{ .action = "output", .id = 2 });
    const tail_shown = tail_read.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, tail_shown, "first 1000 bytes: ") != null);
}

test "background bash handoff spills output after CallState.arena is freed" {
    var dir = try tools.TestDir.init();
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
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = .empty,
        .abort = &abort,
        .jobs = &jobs,
        .call_id = try spill_dir.dupe(u8, "call/handoff"),
        .call_summary = try spill_dir.dupe(u8, "seq 1 15000"),
        .spill = .{
            .dir = dir.tmp.dir,
            .sub_path = try spill_dir.dupe(u8, "session/output"),
            .path = try spill_dir.dupe(u8, spill_path),
            .max_bytes = 1000,
        },
    };
    const bash_tool = dir.registry.find("bash").?;
    const job_id = try jobs.startCall(ctx, bash_tool, args_json);
    // Free all caller-owned buffers immediately; CallState.arena also frees on handoff.
    spill_arena.deinit();

    for (0..500) |_| {
        if (jobs.running() == 0) break;
        sleepMs(10);
    }
    const out = dir.call("job", .{ .action = "output", .id = job_id });
    const shown = out.body[0].bundle.segments().?.text;
    try testing.expect(std.mem.find(u8, shown, "first 1000 bytes: ") != null);
}

test "a job reads again the start of a character that the output before it ends with" {
    const JobEnds = struct {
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
            self.done.set(testing.io);
        }
    };
    var ends: JobEnds = .{};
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
        .{ .pid = child.id.?, .output = output, .call = .{} },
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
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const result = dir.callJson("bash", "{\"command\":\"pwd\"}");
    try testing.expect(!result.is_error);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const here = buffer[0..try std.process.currentPath(testing.io, &buffer)];
    try testing.expect(std.mem.startsWith(u8, result.text, here));
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
}

test "bash and job validate arguments and require a Jobs instance" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "bash", "{\"cwd\":\".\",\"timeout\":5}", "invalid arguments for bash: missing command" },
        .{ "job", "{\"action\":\"output\"}", "invalid arguments for job: missing id" },
        .{ "job", "{\"id\":1}", "invalid arguments for job: missing action" },
        .{
            "bash",
            "{\"command\":\"true\",\"cwd\":\".\",\"background\":true}",
            "background jobs are not available here",
        },
        .{ "job", "{\"action\":\"output\",\"id\":1}", "background jobs are not available here" },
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
    try testing.expectEqualStrings("there is no job 9", dir.call("job", .{ .action = "output", .id = 9 }).text);
}

test "Jobs.deinit kills running jobs and reports each completion once" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const JobEnds = struct {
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
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.lines.append(testing.allocator, copy) catch testing.allocator.free(copy);
        }
    };
    var ends: JobEnds = .{};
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
        sleepMs(10);
    }
    try testing.expectEqual(1, jobs.running());
    jobs.deinit();
    jobs_deinited = true;
    try testing.expectEqual(2, ends.lines.items.len);
    try testing.expect(std.mem.startsWith(u8, ends.lines.items[0], "job 1 (`true`) ended with exit code 0"));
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
    const code = shown.body[0].bundle.code() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("bash", code.language);
    try testing.expectEqual(@as(usize, 1), code.lines.len);
    try testing.expectEqual(@as(?u32, null), code.lines[0].number);
    try testing.expectEqualStrings("if true; then echo hi; fi", code.lines[0].text);
    try testing.expectEqualStrings("if true; then echo hi; fi", shown.body[0].bundle.plain().?);

    const notes = shown.body[1].bundle.segments() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("in sub  in the background", notes.text);
    try testing.expectEqual(tools.content.Role.muted, notes.runs[0].style.role);
}

test "background bash end events include short output inline and truncate long output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const Capture = struct {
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
            self.lock.lockUncancelable(testing.io);
            defer self.lock.unlock(testing.io);
            // ziglint-ignore: Z026
            self.lines.append(testing.allocator, testing.allocator.dupe(u8, text) catch return) catch {};
            if (self.lines.items.len >= self.expected) self.done.set(testing.io);
        }
    };
    var cap: Capture = .{ .expected = 2 };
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
            try testing.expect(std.mem.endsWith(u8, line, "\n\nshort-bash-output"));
            try testing.expect(std.mem.find(u8, line, "omitted") == null);
            try testing.expect(std.mem.find(u8, line, "truncated") == null);
        }
        if (std.mem.find(u8, line, "job 2 (") != null) {
            saw_long = true;
            const marker = "\n\n[earlier output omitted; use job output to read more]\n\n";
            const pos = std.mem.find(u8, line, marker) orelse return error.TestUnexpectedResult;
            const body = line[pos + marker.len ..];
            try testing.expect(std.mem.startsWith(u8, body, "line-"));
            try testing.expect(std.mem.endsWith(u8, body, "line-200-zzzzzzzzzzzz"));
            try testing.expect(std.mem.find(u8, body, "line-001-") == null);
            try testing.expect(body.len <= 2048);
        }
    }
    try testing.expect(saw_short);
    try testing.expect(saw_long);

    // Full output of job 2 is still readable via `job output`.
    const full = dir.call("job", .{ .action = "output", .id = 2 });
    try testing.expect(!full.is_error);
    try testing.expect(std.mem.find(u8, full.text, "line-001-zzzzzzzzzzzz") != null);
    try testing.expect(std.mem.find(u8, full.text, "line-200-zzzzzzzzzzzz") != null);
}

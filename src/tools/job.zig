//! Background jobs and the `job` tool that manages them. One table holds both
//! bash process jobs and generic background tool calls, scoped per starting
//! agent with a per-agent cap.

const std = @import("std");
const bash = @import("bash.zig");
const content = @import("../ui/content.zig");
const Latch = @import("../Latch.zig");
const OutputFile = @import("bash/OutputFile.zig");
const sandbox = @import("../sandbox.zig");
const schema = @import("schema.zig");
const tools = @import("../tools.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const definition = .{
    .name = "job",
    .description = "Manage background jobs started by this agent. action=status lists all jobs when id is omitted, " ++
        "or shows one job's status. action=output reads new output since the last read or the final result. " ++
        "action=wait blocks until the job ends or times out (default 30s). action=stop cancels a running job. " ++
        "action=close removes an ended job and frees its output.",
    .prompt = &.{
        "Use job to check status, read output, wait on, stop, or close background jobs.",
    },
    .background = .never,
    .Args = Args,
    .execute = execute,
};

pub const Action = enum { status, output, wait, stop, close };

pub const Args = struct {
    action: schema.Enum(Action, .{
        .description = "status checks one job or lists all jobs; output reads new output or the final result; " ++
            "wait blocks until the job ends or times out; stop cancels a running job; close removes an ended job.",
    }),
    id: ?schema.Integer(.{
        .description = "The number of the job. Optional for status (omit to list all jobs).",
        .min = 1,
        .max = std.math.maxInt(u32),
    }) = null,
    timeout: ?schema.Integer(.{
        .description = "Maximum seconds to wait when action=wait (default 30, max 300).",
        .min = 1,
        .max = 300,
    }) = null,
};

const default_wait_seconds: i64 = 30;

pub const Data = bash.Data;
pub const resultData = bash.resultData;
pub const renderResult = bash.renderResult;

pub fn execute(ctx: tools.Context, arena: Allocator, args: Args) !bash.Output {
    const id: ?u32 = switch (args.action.value) {
        .status => if (args.id) |given| @intCast(given.value) else null,
        .output, .wait, .stop, .close => try requireId(ctx, args.id),
    };
    const jobs = ctx.jobs orelse return bash.invalid(ctx, "background jobs are not available here");
    const agent_id = ctx.metadata.agent_id orelse "";

    switch (args.action.value) {
        .status => {
            if (id) |target| {
                const info = try jobs.statusOf(arena, agent_id, target) orelse {
                    return bash.invalid(ctx, try arena.print("there is no job {d}", .{target}));
                };
                return formatStatus(arena, info);
            }
            const listed = try jobs.list(arena, agent_id);
            return formatList(arena, listed);
        },
        .output => {
            const target = id.?;
            const report = try jobs.read(arena, agent_id, target) orelse {
                return bash.invalid(ctx, try arena.print("there is no job {d}", .{target}));
            };
            return formatReport(ctx, arena, target, report, null);
        },
        .wait => {
            const target = id.?;
            const seconds = if (args.timeout) |given| given.value else default_wait_seconds;
            const timeout_ms: u64 = @intCast(seconds * std.time.ms_per_s);
            const outcome = try jobs.wait(arena, agent_id, target, timeout_ms, ctx.abort) orelse {
                return bash.invalid(ctx, try arena.print("there is no job {d}", .{target}));
            };
            const wait_note: ?[]const u8 = if (outcome.aborted)
                try arena.print("[wait interrupted; job {d} is still running]", .{target})
            else if (outcome.timed_out)
                try arena.print("[job {d} is still running after waiting {d}s]", .{ target, seconds })
            else
                null;
            return formatReport(ctx, arena, target, outcome.report, wait_note);
        },
        .stop => {
            const target = id.?;
            return switch (jobs.stop(agent_id, target)) {
                .stopped => .{
                    .text = try arena.print("stopped job {d}", .{target}),
                    .job = .{ .id = target, .state = .{ .ended = .stopped } },
                },
                .not_found => bash.invalid(ctx, try arena.print("there is no job {d}", .{target})),
                .not_running => bash.invalid(ctx, try arena.print("job {d} is not running", .{target})),
            };
        },
        .close => {
            const target = id.?;
            return switch (jobs.close(agent_id, target)) {
                .closed => .{
                    .text = try arena.print("closed job {d}", .{target}),
                },
                .not_found => bash.invalid(ctx, try arena.print("there is no job {d}", .{target})),
                .still_running => bash.invalid(
                    ctx,
                    try arena.print("job {d} is still running; stop it before closing", .{target}),
                ),
            };
        },
    }
}

fn requireId(ctx: tools.Context, id: @FieldType(Args, "id")) !u32 {
    const given = id orelse return bash.invalid(ctx, "invalid arguments for job: missing id");
    return @intCast(given.value);
}

fn formatStatus(arena: Allocator, info: Jobs.Summary) !bash.Output {
    const seconds = @as(f64, @floatFromInt(info.elapsed_ms)) / std.time.ms_per_s;
    var line_buffer: [256]u8 = undefined;
    const text = if (info.status) |ended|
        try arena.print("[{s}]", .{bash.statusLine(&line_buffer, info.id, ended, seconds)})
    else
        try arena.print("[job {d} ({s}) is running, elapsed {d:.2}s]", .{ info.id, info.tool, seconds });
    return .{
        .text = text,
        .job = .{
            .id = info.id,
            .state = if (info.status) |ended| .{ .ended = ended } else .running,
        },
    };
}

fn formatList(arena: Allocator, listed: []const Jobs.Summary) !bash.Output {
    if (listed.len == 0) {
        return .{ .text = "no background jobs" };
    }
    var out: std.ArrayList(u8) = .empty;
    for (listed, 0..) |info, index| {
        if (index > 0) try out.append(arena, '\n');
        const seconds = @as(f64, @floatFromInt(info.elapsed_ms)) / std.time.ms_per_s;
        if (info.status) |ended| {
            var line_buffer: [256]u8 = undefined;
            try out.print(
                arena,
                "{s} ({s})",
                .{ bash.statusLine(&line_buffer, info.id, ended, seconds), info.tool },
            );
        } else {
            try out.print(arena, "job {d} ({s}): running ({d:.2}s)", .{ info.id, info.tool, seconds });
        }
    }
    return .{ .text = out.items };
}

fn formatReport(
    ctx: tools.Context,
    arena: Allocator,
    id: u32,
    report: Jobs.Report,
    override_line: ?[]const u8,
) !bash.Output {
    const seconds = @as(f64, @floatFromInt(report.elapsed_ms)) / std.time.ms_per_s;
    var line_buffer: [256]u8 = undefined;
    const line = override_line orelse if (report.status) |ended|
        try arena.print("[{s}{s}]", .{
            bash.statusLine(&line_buffer, id, ended, seconds),
            if (report.incomplete) Jobs.incomplete_note else "",
        })
    else
        try arena.print("[job {d} is running, elapsed {d:.2}s]", .{ id, seconds });
    const watch = if (report.is_process) if (ctx.sandbox) |limits| limits.watch else null else null;
    const denied = if (watch) |found| try found.record.take(arena, report.call) else &.{};
    const lines = try bash.explain(ctx, arena, denied);
    const shaped = try bash.shape(arena, report.text, report.text.len + report.omitted, lines, line, report.file);
    const file = report.file orelse bash.Spilled{};
    return .{
        .text = shaped.text,
        .output = shaped.output,
        .omitted = shaped.omitted,
        .denied = lines,
        .file = if (report.file != null and file.failure == null) file.path else null,
        .file_bytes = file.bytes,
        .file_total = file.total,
        .job = .{
            .id = id,
            .state = if (report.status) |ended| .{ .ended = ended } else .running,
        },
    };
}

/// Action performed on the target background job.
pub fn renderCall(
    arena: Allocator,
    _: tools.RenderContext,
    args: Args,
) Allocator.Error!tools.RenderedCall {
    if (args.id) |given| {
        const verb = switch (args.action.value) {
            .status => "status of job",
            .output => "output of job",
            .wait => "wait for job",
            .stop => "stop job",
            .close => "close job",
        };
        return .{ .summary = try tools.content.text(arena, try arena.print("{s} {d}", .{ verb, given.value })) };
    }
    return .{ .summary = try tools.content.text(arena, "list jobs") };
}

/// The most new output returned by one read.
const max_read = 50 * 1024;
const max_kept = 2 * max_read;
/// The most result text included directly in a job's end event.
const max_event_result = 2048;

pub const Jobs = struct {
    gpa: Allocator,
    io: Io,
    /// Maximum jobs (running and ended) held per agent.
    max_per_agent: u32 = 16,
    /// Held briefly by job tasks and by callers that read or manage them.
    mutex: Io.Mutex = .init,
    /// Insertion-ordered map from job id to job, so the oldest ended entry for
    /// an agent is the first ended match in iteration order.
    entries: std.array_hash_map.Auto(u32, *Job) = .empty,
    next_id: u32 = 1,
    /// Receives each job that ended, on the job's task. Set it with `listen`.
    ended: ?Ended = null,
    /// How many end reports are on their way to `ended`.
    sending: usize = 0,

    /// Callback invoked with the starting agent id, tool name, job id, and
    /// completion summary text. Must copy any retained data.
    pub const Ended = struct {
        ctx: *anyopaque,
        send: *const fn (ctx: *anyopaque, agent_id: []const u8, tool: []const u8, id: u32, text: []const u8) void,
    };

    pub const incomplete_note = "; output may be incomplete";

    pub const Error = Allocator.Error || Io.ConcurrentError || error{
        JobsFull,
        JobsDisabled,
    };

    pub const Status = union(enum) {
        exited: u32,
        signal: u32,
        completed,
        failed,
        stopped,
    };

    pub const Summary = struct {
        id: u32,
        tool: []const u8,
        label: []const u8,
        status: ?Status,
        elapsed_ms: u64,
    };

    pub const Inspect = struct {
        summary: Summary,
        output: []const u8,
    };

    pub const Report = struct {
        tool: []const u8,
        /// The output since the last read, at most `max_read` bytes of its end.
        text: []const u8,
        /// How many bytes of that output were left out.
        omitted: u64,
        /// Null while the job runs.
        status: ?Status,
        /// Ended without reading the output pipe to EOF (bash process jobs).
        incomplete: bool,
        elapsed_ms: u64,
        call: u64,
        /// The file that keeps all of the output, or why it failed.
        file: ?OutputFile.Spilled = null,
        /// Whether this report is from a bash process job.
        is_process: bool = false,
    };

    pub const WaitOutcome = struct {
        report: Report,
        timed_out: bool,
        aborted: bool,
    };

    pub const StopResult = enum { stopped, not_found, not_running };
    pub const CloseResult = enum { closed, not_found, still_running };

    pub fn init(gpa: Allocator, io: Io) Jobs {
        return .{ .gpa = gpa, .io = io };
    }

    /// Stops every running job, waits for all tasks to exit, and disconnects
    /// the listener. Safe to call more than once.
    pub fn shutdown(self: *Jobs) void {
        while (true) {
            const job = next: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.entries.count() == 0) break :next null;
                const entry = self.entries.pop().?;
                stopLocked(self.io, entry.value);
                break :next entry.value;
            } orelse break;
            job.awaitAndDeinit(self.gpa, self.io);
        }
    }

    /// Ends every job that still runs and frees them all.
    pub fn deinit(self: *Jobs) void {
        self.shutdown();
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    /// Starts `tool` with `args_json` as a background job for the caller in
    /// `ctx`, returning the assigned job id.
    pub fn startCall(
        self: *Jobs,
        ctx: tools.Context,
        tool: *const tools.Tool,
        args_json: []const u8,
    ) Error!u32 {
        const agent_id = ctx.metadata.agent_id orelse "";
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        job.* = .{
            .jobs = self,
            .id = undefined,
            .agent_id = try self.gpa.dupe(u8, agent_id),
            .tool = try self.gpa.dupe(u8, tool.name),
            .label = try self.gpa.dupe(u8, tool.name),
            .started = Io.Clock.awake.now(self.io),
            .kind = .{ .call = .{
                .arena = .init(self.gpa),
                .tool = tool,
                .ctx = undefined,
                .args_json = "",
            } },
        };
        errdefer {
            self.gpa.free(job.agent_id);
            self.gpa.free(job.tool);
            self.gpa.free(job.label);
            job.kind.call.arena.deinit();
        }
        try snapshotCall(self.io, &job.kind.call, ctx, args_json);

        const reaped = try self.reserveSlot(agent_id, job);
        if (reaped) |old| old.awaitAndDeinit(self.gpa, self.io);
        return job.id;
    }

    /// Adopts process group `pid` (running `command` for `agent_id`) and its
    /// output pipe. `seen` is previously read output out of `total` bytes
    /// (excluding any trailing partial UTF-8 sequence, which resumes on the
    /// next read). `call` tags sandbox denials and ends with the job. Takes
    /// ownership of `file` on success and closes it on completion. Returns the
    /// assigned job id.
    pub fn adopt(
        self: *Jobs,
        agent_id: []const u8,
        command: []const u8,
        pid: std.posix.pid_t,
        output: Io.File,
        seen: []const u8,
        total: u64,
        started: Io.Timestamp,
        call: sandbox.Call,
        file: ?OutputFile,
    ) Error!u32 {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const owner = try self.gpa.dupe(u8, agent_id);
        errdefer self.gpa.free(owner);
        const tool_name = try self.gpa.dupe(u8, "bash");
        errdefer self.gpa.free(tool_name);
        const label = try self.gpa.dupe(u8, command);
        errdefer self.gpa.free(label);
        job.* = .{
            .jobs = self,
            .id = undefined,
            .agent_id = owner,
            .tool = tool_name,
            .label = label,
            .started = started,
            .kind = .{ .process = .{
                .pid = pid,
                .output = output,
                .call = call,
            } },
        };
        if (file) |given| {
            job.kind.process.file = given;
            job.kind.process.file.?.name = try self.gpa.dupe(u8, given.name);
        }
        errdefer if (job.kind.process.file) |given| self.gpa.free(given.name);
        try job.kept.appendSlice(self.gpa, seen);
        errdefer job.kept.deinit(self.gpa);
        const initial_total = @max(total, seen.len);
        job.total = initial_total;
        job.read_to = initial_total - content.partialEnd(seen);
        job.lines = std.mem.countScalar(u8, seen, '\n');

        const reaped = try self.reserveSlot(agent_id, job);
        if (reaped) |old| old.awaitAndDeinit(self.gpa, self.io);
        return job.id;
    }

    /// Reserves a slot for `job` under `agent_id`, reaping the oldest ended
    /// entry for that agent if the cap is reached, and starts its task(s).
    fn reserveSlot(self: *Jobs, agent_id: []const u8, job: *Job) Error!?*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.max_per_agent == 0) return error.JobsDisabled;

        var count: u32 = 0;
        var oldest_ended: ?u32 = null;
        for (self.entries.keys(), self.entries.values()) |id, entry| {
            if (!std.mem.eql(u8, entry.agent_id, agent_id)) continue;
            count += 1;
            if (oldest_ended == null and entry.status != null and entry.waiters == 0) {
                oldest_ended = id;
            }
        }
        var reaped: ?*Job = null;
        if (count >= self.max_per_agent) {
            const victim = oldest_ended orelse return error.JobsFull;
            reaped = self.entries.fetchOrderedRemove(victim).?.value;
        }
        errdefer if (reaped) |old| {
            // Re-insert victim if spawning the new job fails so we do not lose it.
            self.entries.putAssumeCapacity(old.id, old);
        };

        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        job.id = self.next_id;
        switch (job.kind) {
            .process => |*proc| {
                proc.reader = try self.io.concurrent(Job.readAll, .{job});
                errdefer _ = proc.reader.cancel(self.io);
                job.task = try self.io.concurrent(Job.runProcess, .{job});
            },
            .call => {
                job.task = try self.io.concurrent(Job.runCall, .{job});
            },
        }
        job.has_task = true;
        self.next_id += 1;
        self.entries.putAssumeCapacity(job.id, job);
        job.ready.set(self.io);
        return reaped;
    }

    fn findFor(self: *Jobs, agent_id: []const u8, id: u32) ?*Job {
        const job = self.entries.get(id) orelse return null;
        if (!std.mem.eql(u8, job.agent_id, agent_id)) return null;
        return job;
    }

    /// Sets the receiver for each job that ends, or none. Returns once no
    /// report is on its way to the one before.
    pub fn listen(self: *Jobs, ended: ?Ended) void {
        self.mutex.lockUncancelable(self.io);
        self.ended = ended;
        while (self.sending > 0) {
            self.mutex.unlock(self.io);
            // ziglint-ignore: Z026
            Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
            self.mutex.lockUncancelable(self.io);
        }
        self.mutex.unlock(self.io);
    }

    /// Lists all jobs started by `agent_id`, in creation order.
    pub fn list(self: *Jobs, arena: Allocator, agent_id: []const u8) Allocator.Error![]Summary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var items: std.ArrayList(Summary) = .empty;
        for (self.entries.values()) |job| {
            if (!std.mem.eql(u8, job.agent_id, agent_id)) continue;
            try items.append(arena, try job.summary(arena, self.io));
        }
        return items.items;
    }

    /// Status summary for job `id` if it belongs to `agent_id`.
    pub fn statusOf(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Summary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.findFor(agent_id, id) orelse return null;
        return try job.summary(arena, self.io);
    }

    /// Returns a non-destructive snapshot of job `id` (summary plus buffered
    /// output or result text without advancing the incremental read cursor), or
    /// null if no such job belongs to `agent_id`.
    pub fn inspect(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Inspect {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.findFor(agent_id, id) orelse return null;
        const output = try job.snapshotOutput(arena);
        return .{
            .summary = try job.summary(arena, self.io),
            .output = output,
        };
    }

    /// Returns incremental output and status for job `id` since the last read,
    /// or null if no such job belongs to `agent_id`.
    pub fn read(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.findFor(agent_id, id) orelse return null;
        return try job.readLocked(arena, self.io);
    }

    /// Waits for job `id` to end, up to `timeout_ms` milliseconds or until
    /// `abort` is set, then reads its report. Returns null if no such job
    /// belongs to `agent_id`.
    pub fn wait(
        self: *Jobs,
        arena: Allocator,
        agent_id: []const u8,
        id: u32,
        timeout_ms: u64,
        abort: *Latch,
    ) Allocator.Error!?WaitOutcome {
        self.mutex.lockUncancelable(self.io);
        const job = self.findFor(agent_id, id) orelse {
            self.mutex.unlock(self.io);
            return null;
        };
        if (job.status != null) {
            defer self.mutex.unlock(self.io);
            return .{
                .report = try job.readLocked(arena, self.io),
                .timed_out = false,
                .aborted = false,
            };
        }
        job.waiters += 1;
        self.mutex.unlock(self.io);

        var wake: Io.Event = .unset;
        var on_done: Latch.Listener = .{ .event = &wake };
        var on_abort: Latch.Listener = .{ .event = &wake };
        job.done.listen(self.io, &on_done);
        defer job.done.unlisten(self.io, &on_done);
        abort.listen(self.io, &on_abort);
        defer abort.unlisten(self.io, &on_abort);

        const timeout: Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake },
        };
        const timed_out = if (wake.waitTimeout(self.io, timeout)) false else |err| switch (err) {
            error.Timeout => true,
            error.Canceled => false,
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        job.waiters -= 1;
        const report = try job.readLocked(arena, self.io);
        return .{
            .report = report,
            .timed_out = timed_out and report.status == null,
            .aborted = abort.isSet() and report.status == null,
        };
    }

    /// Stops job `id` if it belongs to `agent_id` and is still running.
    pub fn stop(self: *Jobs, agent_id: []const u8, id: u32) StopResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.findFor(agent_id, id) orelse return .not_found;
        if (job.status != null) return .not_running;
        stopLocked(self.io, job);
        return .stopped;
    }

    /// Removes and frees ended job `id` if it belongs to `agent_id`.
    pub fn close(self: *Jobs, agent_id: []const u8, id: u32) CloseResult {
        const job = removed: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const found = self.findFor(agent_id, id) orelse return .not_found;
            if (found.status == null or found.waiters > 0) return .still_running;
            break :removed self.entries.fetchOrderedRemove(id).?.value;
        };
        job.awaitAndDeinit(self.gpa, self.io);
        return .closed;
    }

    /// How many jobs still run across all agents.
    pub fn running(self: *Jobs) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.entries.values()) |job| count += @intFromBool(job.status == null);
        return count;
    }

    /// How many jobs started by `agent_id` still run.
    pub fn runningFor(self: *Jobs, agent_id: []const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.entries.values()) |job| {
            if (job.status == null and std.mem.eql(u8, job.agent_id, agent_id)) count += 1;
        }
        return count;
    }

    /// Stops every running job started by `agent_id`.
    pub fn stopFor(self: *Jobs, agent_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.values()) |job| {
            if (job.status != null or !std.mem.eql(u8, job.agent_id, agent_id)) continue;
            stopLocked(self.io, job);
        }
    }

    fn stopLocked(io: Io, job: *Job) void {
        if (job.status != null) return;
        job.stopping = true;
        switch (job.kind) {
            .process => |proc| {
                // ziglint-ignore: Z026
                std.posix.kill(-proc.pid, .KILL) catch {};
            },
            .call => |*call| call.abort.set(io),
        }
    }
};

const CallState = struct {
    arena: std.heap.ArenaAllocator,
    abort: Latch = .{},
    tool: *const tools.Tool,
    ctx: tools.Context,
    args_json: []const u8,
    allowed: []const []const u8 = &.{},
    result_text: []const u8 = "",
    result_read: bool = false,

    fn allows(ctx: ?*const anyopaque, name: []const u8) bool {
        const self: *const CallState = @ptrCast(@alignCast(ctx.?));
        for (self.allowed) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }
        return false;
    }
};

const ProcessState = struct {
    pid: std.posix.pid_t,
    output: Io.File,
    call: sandbox.Call,
    reader: Io.Future(bool) = undefined,
    drained: Io.Event = .unset,
    incomplete: bool = false,
    /// Keeps all of a long output.
    file: ?OutputFile = null,
};

const Job = struct {
    jobs: *Jobs,
    id: u32,
    agent_id: []const u8,
    tool: []const u8,
    label: []const u8,
    started: Io.Timestamp,
    kind: union(enum) {
        process: ProcessState,
        call: CallState,
    },
    task: Io.Future(void) = undefined,
    has_task: bool = false,
    /// Set once `reserveSlot` commits so worker tasks never touch uninitialized state.
    ready: Io.Event = .unset,
    /// Set once `status` is populated, waking any `wait` callers.
    done: Latch = .{},
    /// Number of callers currently blocked in `wait` on this job.
    waiters: u32 = 0,
    /// The end of the output, at most `max_kept` bytes.
    kept: std.ArrayList(u8) = .empty,
    /// Every byte of output so far, also those no longer kept.
    total: u64 = 0,
    /// Newline count seen so far, to start the spill file when lines pass the limit.
    lines: u64 = 0,
    /// Where the last read ended, in the count of `total`.
    read_to: u64 = 0,
    status: ?Jobs.Status = null,
    /// How long the job ran, once it ended.
    ended: ?Io.Duration = null,
    stopping: bool = false,

    fn awaitAndDeinit(self: *Job, gpa: Allocator, io: Io) void {
        if (self.has_task) self.task.await(io);
        self.deinit(gpa);
    }

    fn deinit(self: *Job, gpa: Allocator) void {
        gpa.free(self.agent_id);
        gpa.free(self.tool);
        gpa.free(self.label);
        switch (self.kind) {
            .process => |*proc| if (proc.file) |*file| {
                file.close(self.jobs.io);
                gpa.free(file.name);
            },
            .call => |*call| call.arena.deinit(),
        }
        self.kept.deinit(gpa);
        gpa.destroy(self);
    }

    fn elapsedMs(self: *const Job, io: Io) u64 {
        const span = self.ended orelse self.started.untilNow(io, .awake);
        return @intCast(@divTrunc(@max(span.nanoseconds, 0), std.time.ns_per_ms));
    }

    fn summary(self: *const Job, arena: Allocator, io: Io) Allocator.Error!Jobs.Summary {
        return .{
            .id = self.id,
            .tool = try arena.dupe(u8, self.tool),
            .label = try arena.dupe(u8, self.label),
            .status = self.status,
            .elapsed_ms = self.elapsedMs(io),
        };
    }

    fn snapshotOutput(self: *const Job, arena: Allocator) Allocator.Error![]const u8 {
        const kept = self.kept.items;
        if (self.kind == .call and self.kind.call.result_text.len > 0) {
            const result = self.kind.call.result_text;
            if (kept.len == 0 or std.mem.eql(u8, kept, result)) return try arena.dupe(u8, result);
            const gap = if (std.mem.endsWith(u8, kept, "\n")) "\n" else "\n\n";
            return try std.mem.concat(arena, u8, &.{ kept, gap, result });
        }
        return try arena.dupe(u8, kept);
    }

    fn readLocked(self: *Job, arena: Allocator, io: Io) Allocator.Error!Jobs.Report {
        const start = self.total - self.kept.items.len;
        const from = @max(self.read_to, start);
        const lost = from - self.read_to;
        const new = self.kept.items[from - start ..];
        var skip = new.len -| max_read;
        if (lost > 0 or skip > 0) {
            const cut = skip;
            while (skip < new.len and skip - cut < 3 and new[skip] & 0xC0 == 0x80) skip += 1;
        }
        var shown = new[skip..];
        const held = if (self.ended == null) content.partialEnd(shown) else 0;
        shown = shown[0 .. shown.len - held];
        self.read_to = self.total - held;

        const is_process = self.kind == .process;
        var text = try arena.dupe(u8, shown);
        if (self.kind == .call) {
            const call = &self.kind.call;
            if (self.status != null and !call.result_read and call.result_text.len > 0) {
                call.result_read = true;
                if (text.len == 0) {
                    text = try arena.dupe(u8, call.result_text);
                } else if (!std.mem.eql(u8, text, call.result_text)) {
                    const gap = if (std.mem.endsWith(u8, text, "\n")) "\n" else "\n\n";
                    text = try std.mem.concat(arena, u8, &.{ text, gap, call.result_text });
                }
            }
        }
        return .{
            .tool = try arena.dupe(u8, self.tool),
            .text = text,
            .omitted = lost + skip,
            .status = self.status,
            .incomplete = if (is_process) self.kind.process.incomplete else false,
            .elapsed_ms = self.elapsedMs(io),
            .call = if (is_process) self.kind.process.call.id else 0,
            .file = if (is_process) if (self.kind.process.file) |*file|
                try file.spilled(arena, self.total)
            else
                null else null,
            .is_process = is_process,
        };
    }

    fn append(self: *Job, bytes: []const u8) void {
        const jobs = self.jobs;
        jobs.mutex.lockUncancelable(jobs.io);
        defer jobs.mutex.unlock(jobs.io);
        self.lines += std.mem.countScalar(u8, bytes, '\n');
        self.kept.appendSlice(jobs.gpa, bytes) catch {
            if (self.kind == .process) if (self.kind.process.file) |*file| {
                if (file.file != null) file.save(jobs.io, self.kept.items, bytes, self.total + bytes.len, false);
            };
            return;
        };
        self.total += bytes.len;
        if (self.kind == .process) if (self.kind.process.file) |*file| {
            const many_lines = self.lines > tools.max_output_lines;
            file.save(jobs.io, self.kept.items, bytes, self.total, many_lines);
        };
        if (self.kept.items.len > max_kept) {
            @memmove(self.kept.items[0..max_read], self.kept.items[self.kept.items.len - max_read ..]);
            self.kept.shrinkRetainingCapacity(max_read);
        }
    }

    fn sendOutput(ctx: *anyopaque, _: []const u8, text: []const u8) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.append(text);
    }

    fn readAll(self: *Job) bool {
        const io = self.jobs.io;
        const proc = &self.kind.process;
        defer proc.drained.set(io);
        self.ready.wait(io) catch return false;
        var buffer: [4096]u8 = undefined;
        while (true) {
            const size = proc.output.readStreaming(io, &.{&buffer}) catch |err| return err == error.EndOfStream;
            self.append(buffer[0..size]);
        }
    }

    fn runProcess(self: *Job) void {
        const io = self.jobs.io;
        const proc = &self.kind.process;
        var child: std.process.Child = .{
            .id = proc.pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        const term = child.wait(io);
        // ziglint-ignore: Z026
        std.posix.kill(-proc.pid, .KILL) catch {};
        // ziglint-ignore: Z026
        proc.drained.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        const incomplete = !proc.reader.cancel(io);
        proc.output.close(io);
        if (proc.file) |*file| {
            self.jobs.mutex.lockUncancelable(io);
            defer self.jobs.mutex.unlock(io);
            file.close(io);
        }
        proc.call.end(io);
        const status: Jobs.Status = if (self.stopping) .stopped else if (term) |value| switch (value) {
            .exited => |code| .{ .exited = code },
            .signal => |signal| .{ .signal = @intCast(@backingInt(signal)) },
            else => .{ .exited = 1 },
        } else |_| .{ .exited = 1 };
        self.finishProcess(status, incomplete);
    }

    fn runCall(self: *Job) void {
        const io = self.jobs.io;
        self.ready.waitUncancelable(io);
        const call = &self.kind.call;
        call.ctx.abort = &call.abort;
        call.ctx.output = .{ .ctx = self, .send = sendOutput };
        if (call.ctx.tools != null and call.allowed.len > 0) {
            call.ctx.tools.?.ctx = call;
            call.ctx.tools.?.allows = CallState.allows;
        }
        const result = call.tool.execute(call.tool, call.ctx, call.arena.allocator(), call.args_json);
        self.finishCall(result);
    }

    fn finishProcess(self: *Job, status: Jobs.Status, incomplete: bool) void {
        const jobs = self.jobs;
        const io = jobs.io;
        var line_buffer: [256]u8 = undefined;
        var listener: ?Jobs.Ended = null;
        const line = line: {
            jobs.mutex.lockUncancelable(io);
            defer jobs.mutex.unlock(io);
            listener = jobs.ended;
            if (listener != null) jobs.sending += 1;
            self.ended = self.started.untilNow(io, .awake);
            self.status = status;
            self.kind.process.incomplete = incomplete;
            self.done.set(io);
            const seconds = @as(f64, @floatFromInt(self.ended.?.nanoseconds)) / std.time.ns_per_s;
            const description = describe(&line_buffer, self.id, self.label, status, seconds);
            if (!incomplete) break :line description;
            const suffix = std.mem.print(
                line_buffer[description.len..],
                Jobs.incomplete_note,
                .{},
            ) catch break :line description;
            break :line line_buffer[0 .. description.len + suffix.len];
        };
        const ended = listener orelse return;
        ended.send(ended.ctx, self.agent_id, self.tool, self.id, line);
        jobs.mutex.lockUncancelable(io);
        jobs.sending -= 1;
        jobs.mutex.unlock(io);
    }

    fn finishCall(self: *Job, result: tools.Result) void {
        const jobs = self.jobs;
        const io = jobs.io;
        var listener: ?Jobs.Ended = null;
        var seconds: f64 = 0;
        var final_status: Jobs.Status = undefined;
        {
            jobs.mutex.lockUncancelable(io);
            defer jobs.mutex.unlock(io);
            listener = jobs.ended;
            if (listener != null) jobs.sending += 1;
            self.ended = self.started.untilNow(io, .awake);
            final_status = if (self.stopping) .stopped else if (result.is_error) .failed else .completed;
            self.status = final_status;
            self.kind.call.result_text = result.text;
            self.done.set(io);
            seconds = @as(f64, @floatFromInt(self.ended.?.nanoseconds)) / std.time.ns_per_s;
        }
        const ended = listener orelse return;
        var event_arena: std.heap.ArenaAllocator = .init(jobs.gpa);
        defer event_arena.deinit();
        const text = formatCallEvent(event_arena.allocator(), self.id, self.tool, final_status, seconds, result.text);
        ended.send(ended.ctx, self.agent_id, self.tool, self.id, text);
        jobs.mutex.lockUncancelable(io);
        jobs.sending -= 1;
        jobs.mutex.unlock(io);
    }
};

fn snapshotCall(io: Io, target: *CallState, ctx: tools.Context, args_json: []const u8) Allocator.Error!void {
    _ = io;
    const arena = target.arena.allocator();
    target.args_json = try arena.dupe(u8, args_json);
    var copy = ctx;
    copy.detail = null;
    copy.activity = null;
    copy.actions = null;
    copy.cd = null;
    copy.seen = null;
    copy.nested = null;
    copy.output = null;
    copy.call_id = try arena.dupe(u8, ctx.call_id);
    if (ctx.spill) |spill| {
        copy.spill = .{
            .dir = spill.dir,
            .sub_path = try arena.dupe(u8, spill.sub_path),
            .path = try arena.dupe(u8, spill.path),
            .max_bytes = spill.max_bytes,
        };
    }
    copy.metadata = .{
        .session = if (ctx.metadata.session) |s| try arena.dupe(u8, s) else null,
        .model = if (ctx.metadata.model) |s| try arena.dupe(u8, s) else null,
        .thinking = if (ctx.metadata.thinking) |s| try arena.dupe(u8, s) else null,
        .agent = ctx.metadata.agent,
        .agent_id = if (ctx.metadata.agent_id) |s| try arena.dupe(u8, s) else null,
        .cwd = if (ctx.metadata.cwd) |s| try arena.dupe(u8, s) else null,
        .parent = if (ctx.metadata.parent) |s| try arena.dupe(u8, s) else null,
    };
    if (ctx.tools) |given| {
        if (given.allows) |allows_fn| {
            var kept: std.ArrayList([]const u8) = .empty;
            const defs = try given.registry.definitions(arena);
            for (defs.keys()) |name| {
                if (allows_fn(given.ctx, name)) try kept.append(arena, try arena.dupe(u8, name));
            }
            target.allowed = kept.items;
            copy.tools = .{ .registry = given.registry, .depth = given.depth };
        }
    }
    target.ctx = copy;
}

fn formatCallEvent(
    arena: Allocator,
    id: u32,
    tool: []const u8,
    status: Jobs.Status,
    seconds: f64,
    result_text: []const u8,
) []const u8 {
    var header_buf: [256]u8 = undefined;
    const verb = switch (status) {
        .completed => "completed",
        .failed => "failed",
        .stopped => "was stopped",
        .exited, .signal => "ended",
    };
    const header = std.mem.print(
        &header_buf,
        "job {d} ({s}) {s} after {d:.1}s",
        .{ id, tool, verb, seconds },
    ) catch "job ended";
    const trimmed = std.mem.trim(u8, result_text, &std.ascii.whitespace);
    if (trimmed.len == 0) return arena.dupe(u8, header) catch "";
    if (trimmed.len <= max_event_result) {
        return arena.print("{s}\n\n{s}", .{ header, trimmed }) catch "";
    }
    const cut = content.cut(trimmed, max_event_result);
    return arena.print(
        "{s}\n\n{s}\n\n[output truncated; use job output to read the rest]",
        .{ header, trimmed[0..cut] },
    ) catch "";
}

/// One line about how job `id` ended.
pub fn describe(buffer: []u8, id: u32, command: []const u8, status: Jobs.Status, seconds: f64) []const u8 {
    const shown = command[0..content.cut(command, 80)];
    const ellipsis = if (shown.len < command.len) "\u{2026}" else "";
    return switch (status) {
        .exited => |code| std.mem.print(
            buffer,
            "job {d} (`{s}{s}`) ended with exit code {d} after {d:.1}s",
            .{ id, shown, ellipsis, code, seconds },
        ),
        .signal => |signal| std.mem.print(
            buffer,
            "job {d} (`{s}{s}`) was killed by signal {d} after {d:.1}s",
            .{ id, shown, ellipsis, signal, seconds },
        ),
        .stopped => std.mem.print(
            buffer,
            "job {d} (`{s}{s}`) was stopped after {d:.1}s",
            .{ id, shown, ellipsis, seconds },
        ),
        .completed => std.mem.print(
            buffer,
            "job {d} ({s}{s}) completed after {d:.1}s",
            .{ id, shown, ellipsis, seconds },
        ),
        .failed => std.mem.print(
            buffer,
            "job {d} ({s}{s}) failed after {d:.1}s",
            .{ id, shown, ellipsis, seconds },
        ),
    } catch buffer[0..0];
}

test "job output compacts without losing readable bytes or changing the omitted count" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    var job: Job = .{
        .jobs = &jobs,
        .id = 1,
        .agent_id = "",
        .tool = "bash",
        .label = "",
        .started = Io.Clock.awake.now(testing.io),
        .kind = .{ .process = .{
            .pid = 0,
            .output = undefined,
            .call = .{},
        } },
    };
    defer job.kept.deinit(testing.allocator);
    try jobs.entries.put(testing.allocator, 1, &job);
    defer jobs.entries.deinit(testing.allocator);

    for ("abcde") |byte| {
        var chunk: [max_read / 2]u8 = @splat(byte);
        job.append(&chunk);
    }
    try testing.expect(job.kept.items.len <= 2 * max_read);
    const first = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(3 * max_read / 2, first.omitted);
    try testing.expectEqual(max_read, first.text.len);
    try testing.expect(std.mem.allEqual(u8, first.text[0 .. max_read / 2], 'd'));
    try testing.expect(std.mem.allEqual(u8, first.text[max_read / 2 ..], 'e'));

    job.append("next");
    const second = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(0, second.omitted);
    try testing.expectEqualStrings("next", second.text);

    var chunk: [max_read - 2]u8 = @splat('f');
    job.append("\u{20AC}");
    job.append(&chunk);
    const third = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(3, third.omitted);
    try testing.expectEqualSlices(u8, &chunk, third.text);

    job.append("a\xe2\x82");
    const head = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(0, head.omitted);
    try testing.expectEqualStrings("a", head.text);
    job.append("\xac");
    try testing.expectEqualStrings("\u{20AC}", (try jobs.read(arena.allocator(), "", 1)).?.text);
    job.append("\xe2");
    job.ended = .zero;
    try testing.expectEqualStrings("\xe2", (try jobs.read(arena.allocator(), "", 1)).?.text);
}

test "a job line cuts a long command between characters" {
    var buffer: [256]u8 = undefined;
    const xs: [79]u8 = @splat('x');
    const line = describe(&buffer, 1, xs ++ "\u{20AC}", .{ .exited = 0 }, 1);
    try std.testing.expectEqualStrings("job 1 (`" ++ xs ++ "\u{2026}`) ended with exit code 0 after 1.0s", line);
}

test "allowed, always, and never background modes control schema and execution" {
    const testing = std.testing;
    const Registry = @import("../registry.zig").Registry;
    const Stub = struct {
        gate: Io.Event = .unset,

        const Self = @This();

        fn run(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            ctx.show("streamed\n");
            self.gate.waitUncancelable(ctx.io);
            if (ctx.abort.isSet()) return tools.plainResult(arena, "cancelled", true);
            return tools.plainResult(arena, arena.print("args={s}", .{args_json}) catch "", false);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stub: Stub = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "slow",
        .description = "Slow tool.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}",
        .ctx = &stub,
        .execute = Stub.run,
    });
    try builder.register(.{
        .name = "always_bg",
        .description = "Always background.",
        .parameters_json = "{\"type\":\"object\"}",
        .background = .always,
        .ctx = &stub,
        .execute = Stub.run,
    });
    const reg = builder.registry();

    // Schema check: allowed gets background; never and always do not.
    const defs = try reg.definitions(arena);
    for ([_][]const u8{ "write", "edit", "job", "cd", "always_bg" }) |name| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, defs.get(name).?.parameters_json, .{});
        if (parsed.object.get("properties")) |props| {
            try testing.expect(!props.object.contains("background"));
        }
    }
    for ([_][]const u8{ "bash", "read", "slow" }) |name| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, defs.get(name).?.parameters_json, .{});
        const bg = parsed.object.get("properties").?.object.get("background").?;
        try testing.expectEqualStrings("boolean", bg.object.get("type").?.string);
    }

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = .empty,
        .abort = &abort,
        .jobs = &jobs,
        .metadata = .{ .agent_id = "agent-a" },
    };

    // background = false runs in foreground and strips the background key.
    stub.gate.set(testing.io);
    const fg = reg.call(ctx, arena, "slow", "{\"x\":\"ok\",\"background\":false}");
    try testing.expect(!fg.is_error);
    try testing.expectEqualStrings("args={\"x\":\"ok\"}", fg.text);

    // background = true returns immediately with a job number; job tool reads result.
    stub.gate.reset();
    const started = reg.call(ctx, arena, "slow", "{\"x\":\"bg\",\"background\":true}");
    try testing.expect(!started.is_error);
    try testing.expect(std.mem.find(u8, started.text, "job 1") != null);

    // close on a running job is an error.
    const bad_close = reg.call(ctx, arena, "job", "{\"action\":\"close\",\"id\":1}");
    try testing.expect(bad_close.is_error);
    try testing.expect(std.mem.find(u8, bad_close.text, "still running") != null);

    // Another agent cannot see or manage job 1.
    var other_ctx = ctx;
    other_ctx.metadata.agent_id = "agent-b";
    try testing.expect(reg.call(other_ctx, arena, "job", "{\"action\":\"output\",\"id\":1}").is_error);
    try testing.expect(reg.call(other_ctx, arena, "job", "{\"action\":\"status\",\"id\":1}").is_error);
    try testing.expect(reg.call(other_ctx, arena, "job", "{\"action\":\"stop\",\"id\":1}").is_error);
    try testing.expect(reg.call(other_ctx, arena, "job", "{\"action\":\"close\",\"id\":1}").is_error);
    try testing.expectEqualStrings(
        "no background jobs",
        reg.call(other_ctx, arena, "job", "{\"action\":\"status\"}").text,
    );

    // Release job 1 and wait for it to finish.
    stub.gate.set(testing.io);
    const waited = reg.call(ctx, arena, "job", "{\"action\":\"wait\",\"id\":1,\"timeout\":5}");
    try testing.expect(!waited.is_error);
    try testing.expect(std.mem.find(u8, waited.text, "streamed") != null);
    try testing.expect(std.mem.find(u8, waited.text, "args={\"x\":\"bg\"}") != null);
    try testing.expect(std.mem.find(u8, waited.text, "completed") != null);

    // status lists the job; close removes it.
    const listed = reg.call(ctx, arena, "job", "{\"action\":\"status\"}");
    try testing.expect(!listed.is_error);
    try testing.expect(std.mem.find(u8, listed.text, "job 1") != null);
    const closed = reg.call(ctx, arena, "job", "{\"action\":\"close\",\"id\":1}");
    try testing.expect(!closed.is_error);
    try testing.expect(reg.call(ctx, arena, "job", "{\"action\":\"status\",\"id\":1}").is_error);

    // background = .always starts a job without needing background = true.
    const auto_bg = reg.call(ctx, arena, "always_bg", "{}");
    try testing.expect(!auto_bg.is_error);
    try testing.expect(std.mem.find(u8, auto_bg.text, "job 2") != null);
    const auto_wait = reg.call(ctx, arena, "job", "{\"action\":\"wait\",\"id\":2,\"timeout\":5}");
    try testing.expect(!auto_wait.is_error);
    try testing.expect(std.mem.find(u8, auto_wait.text, "args={}") != null);
}

test "per-agent job cap reaps oldest ended job and refuses when all are running" {
    const testing = std.testing;
    const Registry = @import("../registry.zig").Registry;
    const Gate = struct {
        gate: Io.Event = .unset,

        const Self = @This();

        fn run(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            var wake: Io.Event = .unset;
            var on_abort: Latch.Listener = .{ .event = &wake };
            ctx.abort.listen(ctx.io, &on_abort);
            defer ctx.abort.unlisten(ctx.io, &on_abort);
            if (self.gate.isSet()) return tools.plainResult(arena, "fast", false);
            while (!self.gate.isSet() and !ctx.abort.isSet()) {
                // ziglint-ignore: Z026
                wake.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
            }
            return tools.plainResult(arena, if (ctx.abort.isSet()) "stopped" else "done", ctx.abort.isSet());
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fast_gate: Gate = .{};
    fast_gate.gate.set(testing.io);
    var slow_gate: Gate = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "fast",
        .description = "Fast.",
        .parameters_json = "{}",
        .ctx = &fast_gate,
        .execute = Gate.run,
    });
    try builder.register(.{
        .name = "slow",
        .description = "Slow.",
        .parameters_json = "{}",
        .ctx = &slow_gate,
        .execute = Gate.run,
    });
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    jobs.max_per_agent = 2;
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .environ = .empty,
        .abort = &abort,
        .jobs = &jobs,
        .metadata = .{ .agent_id = "s" },
    };

    // Start two fast jobs and wait for both to end.
    try testing.expect(!reg.call(ctx, arena, "fast", "{\"background\":true}").is_error);
    try testing.expect(!reg.call(ctx, arena, "fast", "{\"background\":true}").is_error);
    try testing.expect(!reg.call(ctx, arena, "job", "{\"action\":\"wait\",\"id\":1,\"timeout\":5}").is_error);
    try testing.expect(!reg.call(ctx, arena, "job", "{\"action\":\"wait\",\"id\":2,\"timeout\":5}").is_error);

    // A third job reaps job 1 (oldest ended) and keeps job 2.
    const third = reg.call(ctx, arena, "slow", "{\"background\":true}");
    try testing.expect(!third.is_error);
    try testing.expect(std.mem.find(u8, third.text, "job 3") != null);
    try testing.expect(reg.call(ctx, arena, "job", "{\"action\":\"status\",\"id\":1}").is_error);
    try testing.expect(!reg.call(ctx, arena, "job", "{\"action\":\"status\",\"id\":2}").is_error);

    // A fourth job reaps job 2; now jobs 3 and 4 are both running.
    const fourth = reg.call(ctx, arena, "slow", "{\"background\":true}");
    try testing.expect(!fourth.is_error);
    try testing.expect(std.mem.find(u8, fourth.text, "job 4") != null);

    // A fifth job is refused while both slots are running.
    const fifth = reg.call(ctx, arena, "slow", "{\"background\":true}");
    try testing.expect(fifth.is_error);
    try testing.expect(std.mem.find(u8, fifth.text, "too many background jobs") != null);

    // wait times out cleanly while job 3 is still running.
    const timed = (try jobs.wait(arena, "s", 3, 20, &abort)).?;
    try testing.expect(timed.timed_out);
    try testing.expect(timed.report.status == null);

    // stop cancels running generic jobs through ctx.abort.
    try testing.expect(!reg.call(ctx, arena, "job", "{\"action\":\"stop\",\"id\":3}").is_error);
    const stopped = reg.call(ctx, arena, "job", "{\"action\":\"wait\",\"id\":3,\"timeout\":5}");
    try testing.expect(!stopped.is_error);
    try testing.expect(std.mem.find(u8, stopped.text, "was stopped") != null);

    slow_gate.gate.set(testing.io);
}

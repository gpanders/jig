//! Commands that go on running after the call that started them ended. Each
//! job owns the process group of its command and the pipe of its output.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The most output that a job keeps; older output is dropped.
const max_kept = 1024 * 1024;
/// The most new output that one read gives back.
const max_read = 50 * 1024;

pub const Jobs = struct {
    gpa: Allocator,
    io: Io,
    /// Held briefly by the tasks of the jobs and by the calls that read them.
    mutex: Io.Mutex = .init,
    jobs: std.ArrayList(*Job) = .empty,
    /// Hears of each job that ended, on the task of the job. Set it with `listen`.
    ended: ?Ended = null,
    /// How many reports of an end are on their way to `ended`.
    sending: usize = 0,

    /// Takes the number of the job and a line about how it ended. It copies what it keeps.
    pub const Ended = struct {
        ctx: *anyopaque,
        send: *const fn (ctx: *anyopaque, id: u32, text: []const u8) void,
    };

    pub const Report = struct {
        /// The output since the last read, at most `max_read` bytes of its end.
        text: []const u8,
        /// How many bytes of that output were left out.
        omitted: u64,
        /// Null while the job runs.
        status: ?Status,
        elapsed_ms: u64,
        call: u64,
    };

    pub const Status = union(enum) {
        exited: u32,
        signal: u32,
        stopped,
    };

    pub fn init(gpa: Allocator, io: Io) Jobs {
        return .{ .gpa = gpa, .io = io };
    }

    /// Ends every job that still runs and frees them all.
    pub fn deinit(self: *Jobs) void {
        for (self.jobs.items) |job| {
            self.mutex.lockUncancelable(self.io);
            const alive = job.status == null;
            self.mutex.unlock(self.io);
            if (alive) std.posix.kill(-job.pid, .KILL) catch {};
            job.task.await(self.io);
            job.deinit(self.gpa);
        }
        self.jobs.deinit(self.gpa);
    }

    /// Takes over the process group `pid`, whose leader runs `command`, and
    /// the read end of its output. `seen` is the output that was read before.
    /// Returns the number of the job.
    /// `call` names the denials of the job's sandbox.
    pub fn adopt(self: *Jobs, command: []const u8, pid: std.posix.pid_t, output: Io.File, seen: []const u8, started: Io.Timestamp, call: u64) !u32 {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        job.* = .{
            .jobs = self,
            .id = @intCast(self.jobs.items.len + 1),
            .command = try self.gpa.dupe(u8, command),
            .pid = pid,
            .output = output,
            .started = started,
            .call = call,
        };
        errdefer self.gpa.free(job.command);
        try job.kept.appendSlice(self.gpa, seen);
        job.total = seen.len;
        job.read_to = seen.len;
        try self.jobs.append(self.gpa, job);
        job.task = try self.io.concurrent(Job.run, .{job});
        return job.id;
    }

    fn find(self: *Jobs, id: u32) ?*Job {
        if (id == 0 or id > self.jobs.items.len) return null;
        return self.jobs.items[id - 1];
    }

    /// Sets who hears of each job that ends, or no one. Returns once no
    /// report is on its way to the one before.
    pub fn listen(self: *Jobs, ended: ?Ended) void {
        self.mutex.lockUncancelable(self.io);
        self.ended = ended;
        while (self.sending > 0) {
            self.mutex.unlock(self.io);
            std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
            self.mutex.lockUncancelable(self.io);
        }
        self.mutex.unlock(self.io);
    }

    pub fn exists(self: *Jobs, id: u32) bool {
        return self.find(id) != null;
    }

    /// The output of job `id` since the last read, and how it stands. Null
    /// when there is no such job.
    pub fn read(self: *Jobs, arena: Allocator, id: u32) Allocator.Error!?Report {
        const job = self.find(id) orelse return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Output that was dropped before anyone read it is lost.
        const start = job.total - job.kept.items.len;
        const from = @max(job.read_to, start);
        const lost = from - job.read_to;
        const new = job.kept.items[from - start ..];
        const shown = new[new.len -| max_read..];
        job.read_to = job.total;
        const end = job.ended orelse job.started.untilNow(self.io, .awake);
        return .{
            .text = try arena.dupe(u8, shown),
            .omitted = lost + new.len - shown.len,
            .status = job.status,
            .elapsed_ms = @intCast(@divTrunc(@max(end.nanoseconds, 0), std.time.ns_per_ms)),
            .call = job.call,
        };
    }

    /// Ends job `id`. Returns false when there is no such job or it ended.
    pub fn stop(self: *Jobs, id: u32) bool {
        const job = self.find(id) orelse return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (job.status != null) return false;
        job.stopping = true;
        std.posix.kill(-job.pid, .KILL) catch {};
        return true;
    }

    /// How many jobs still run.
    pub fn running(self: *Jobs) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.jobs.items) |job| count += @intFromBool(job.status == null);
        return count;
    }
};

const Job = struct {
    jobs: *Jobs,
    id: u32,
    command: []const u8,
    pid: std.posix.pid_t,
    output: Io.File,
    started: Io.Timestamp,
    call: u64,
    task: Io.Future(void) = undefined,
    /// The end of the output, at most `max_kept` bytes.
    kept: std.ArrayList(u8) = .empty,
    /// Every byte of output so far, also those no longer kept.
    total: u64 = 0,
    /// Where the last read ended, in the count of `total`.
    read_to: u64 = 0,
    status: ?Jobs.Status = null,
    /// How long the job ran, once it ended.
    ended: ?Io.Duration = null,
    stopping: bool = false,

    fn deinit(self: *Job, gpa: Allocator) void {
        gpa.free(self.command);
        self.kept.deinit(gpa);
        gpa.destroy(self);
    }

    fn append(self: *Job, bytes: []const u8) void {
        const jobs = self.jobs;
        jobs.mutex.lockUncancelable(jobs.io);
        defer jobs.mutex.unlock(jobs.io);
        self.total += bytes.len;
        self.kept.appendSlice(jobs.gpa, bytes) catch return;
        if (self.kept.items.len > max_kept) {
            const drop = self.kept.items.len - max_kept;
            std.mem.copyForwards(u8, self.kept.items, self.kept.items[drop..]);
            self.kept.shrinkRetainingCapacity(max_kept);
        }
    }

    fn readAll(self: *Job) void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const size = self.output.readStreaming(self.jobs.io, &.{&buffer}) catch return;
            self.append(buffer[0..size]);
        }
    }

    fn run(self: *Job) void {
        const io = self.jobs.io;
        var child: std.process.Child = .{ .id = self.pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
        // The output can stay open after the exit, held by a process that the command started.
        var reading = io.concurrent(readAll, .{self}) catch {
            self.readAll();
            return self.finish(child.wait(io));
        };
        const term = child.wait(io);
        std.posix.kill(-self.pid, .KILL) catch {};
        reading.await(io);
        self.finish(term);
    }

    fn finish(self: *Job, term: std.process.Child.WaitError!std.process.Child.Term) void {
        const jobs = self.jobs;
        const io = jobs.io;
        self.output.close(io);
        var line_buffer: [256]u8 = undefined;
        var listener: ?Jobs.Ended = null;
        const line = line: {
            jobs.mutex.lockUncancelable(io);
            defer jobs.mutex.unlock(io);
            listener = jobs.ended;
            if (listener != null) jobs.sending += 1;
            self.ended = self.started.untilNow(io, .awake);
            const status: Jobs.Status = if (self.stopping) .stopped else if (term) |value| switch (value) {
                .exited => |code| .{ .exited = code },
                .signal => |signal| .{ .signal = @intCast(@backingInt(signal)) },
                else => .{ .exited = 1 },
            } else |_| .{ .exited = 1 };
            self.status = status;
            const seconds = @as(f64, @floatFromInt(self.ended.?.nanoseconds)) / std.time.ns_per_s;
            break :line describe(&line_buffer, self.id, self.command, status, seconds);
        };
        const ended = listener orelse return;
        ended.send(ended.ctx, self.id, line);
        jobs.mutex.lockUncancelable(io);
        jobs.sending -= 1;
        jobs.mutex.unlock(io);
    }
};

/// One line about how job `id` ended.
pub fn describe(buffer: []u8, id: u32, command: []const u8, status: Jobs.Status, seconds: f64) []const u8 {
    const shown = command[0..@min(command.len, 80)];
    const ellipsis = if (shown.len < command.len) "\u{2026}" else "";
    return switch (status) {
        .exited => |code| std.fmt.bufPrint(buffer, "job {d} (`{s}{s}`) ended with exit code {d} after {d:.1}s", .{ id, shown, ellipsis, code, seconds }),
        .signal => |signal| std.fmt.bufPrint(buffer, "job {d} (`{s}{s}`) was killed by signal {d} after {d:.1}s", .{ id, shown, ellipsis, signal, seconds }),
        .stopped => std.fmt.bufPrint(buffer, "job {d} (`{s}{s}`) was stopped after {d:.1}s", .{ id, shown, ellipsis, seconds }),
    } catch buffer[0..0];
}

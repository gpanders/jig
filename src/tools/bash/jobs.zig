//! Commands that go on running after the call that started them ended. Each
//! job owns the process group of its command and the pipe of its output.

const std = @import("std");
const content = @import("../../ui/content.zig");
const OutputFile = @import("OutputFile.zig");
const sandbox = @import("../../sandbox.zig");
const max_output_lines = @import("../../tools.zig").max_output_lines;

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The most new output returned by one read.
const max_read = 50 * 1024;
const max_kept = 2 * max_read;

pub const Jobs = struct {
    gpa: Allocator,
    io: Io,
    /// Held briefly by the tasks of the jobs and by the calls that read them.
    mutex: Io.Mutex = .init,
    jobs: std.ArrayList(*Job) = .empty,
    /// Receives each job that ended, on the job's task. Set it with `listen`.
    ended: ?Ended = null,
    /// How many reports of an end are on their way to `ended`.
    sending: usize = 0,

    /// Callback invoked with the starting agent id, job id, and completion
    /// summary line. Must copy any retained data.
    pub const Ended = struct {
        ctx: *anyopaque,
        send: *const fn (ctx: *anyopaque, agent_id: []const u8, id: u32, text: []const u8) void,
    };

    pub const incomplete_note = "; output may be incomplete";

    pub const Report = struct {
        /// The output since the last read, at most `max_read` bytes of its end.
        text: []const u8,
        /// How many bytes of that output were left out.
        omitted: u64,
        /// Null while the job runs.
        status: ?Status,
        /// Ended without reading the output pipe to EOF.
        incomplete: bool,
        elapsed_ms: u64,
        call: u64,
        /// The file that keeps all of the output, or why it failed.
        file: ?OutputFile.Spilled = null,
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
            // ziglint-ignore: Z026
            if (alive) std.posix.kill(-job.pid, .KILL) catch {};
            job.task.await(self.io);
            job.deinit(self.gpa);
        }
        self.jobs.deinit(self.gpa);
        self.* = undefined;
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
    ) !u32 {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const owner = try self.gpa.dupe(u8, agent_id);
        errdefer self.gpa.free(owner);
        job.* = .{
            .jobs = self,
            .id = undefined,
            .agent_id = owner,
            .command = try self.gpa.dupe(u8, command),
            .pid = pid,
            .output = output,
            .started = started,
            .call = call,
        };
        errdefer self.gpa.free(job.command);
        if (file) |given| {
            job.file = given;
            job.file.?.name = try self.gpa.dupe(u8, given.name);
        }
        errdefer if (job.file) |given| self.gpa.free(given.name);
        try job.kept.appendSlice(self.gpa, seen);
        errdefer job.kept.deinit(self.gpa);
        const initial_total = @max(total, seen.len);
        job.total = initial_total;
        job.read_to = initial_total - content.partialEnd(seen);
        job.lines = std.mem.countScalar(u8, seen, '\n');

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.jobs.ensureUnusedCapacity(self.gpa, 1);
        job.id = @intCast(self.jobs.items.len + 1);
        job.reader = try self.io.concurrent(Job.readAll, .{job});
        errdefer _ = job.reader.cancel(self.io);
        job.task = try self.io.concurrent(Job.run, .{job});
        self.jobs.appendAssumeCapacity(job);
        job.ready.set(self.io);
        return job.id;
    }

    fn find(self: *Jobs, id: u32) ?*Job {
        if (id == 0 or id > self.jobs.items.len) return null;
        return self.jobs.items[id - 1];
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

    pub fn exists(self: *Jobs, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.find(id) != null;
    }

    /// Returns incremental output and status for job `id` since the last read,
    /// or null if no such job exists.
    pub fn read(self: *Jobs, arena: Allocator, id: u32) Allocator.Error!?Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.find(id) orelse return null;
        // Output that was dropped before anyone read it is lost.
        const start = job.total - job.kept.items.len;
        const from = @max(job.read_to, start);
        const lost = from - job.read_to;
        const new = job.kept.items[from - start ..];
        var skip = new.len -| max_read;
        if (lost > 0 or skip > 0) {
            const cut = skip;
            while (skip < new.len and skip - cut < 3 and new[skip] & 0xC0 == 0x80) skip += 1;
        }
        var shown = new[skip..];
        // A character that the job has not finished writing comes with the next read.
        const held = if (job.ended == null) content.partialEnd(shown) else 0;
        shown = shown[0 .. shown.len - held];
        job.read_to = job.total - held;
        const end = job.ended orelse job.started.untilNow(self.io, .awake);
        return .{
            .text = try arena.dupe(u8, shown),
            .omitted = lost + skip,
            .status = job.status,
            .incomplete = job.incomplete,
            .elapsed_ms = @intCast(@divTrunc(@max(end.nanoseconds, 0), std.time.ns_per_ms)),
            .call = job.call.id,
            .file = if (job.file) |*file| try file.spilled(arena, job.total) else null,
        };
    }

    /// Ends job `id`. Returns false when there is no such job or it ended.
    pub fn stop(self: *Jobs, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.find(id) orelse return false;
        if (job.status != null) return false;
        job.stopping = true;
        // ziglint-ignore: Z026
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

    /// How many jobs started by `agent_id` still run.
    pub fn runningFor(self: *Jobs, agent_id: []const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.jobs.items) |job| {
            if (job.status == null and std.mem.eql(u8, job.agent_id, agent_id)) count += 1;
        }
        return count;
    }

    /// Stops every running job started by `agent_id`.
    pub fn stopFor(self: *Jobs, agent_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.jobs.items) |job| {
            if (job.status != null or !std.mem.eql(u8, job.agent_id, agent_id)) continue;
            job.stopping = true;
            // ziglint-ignore: Z026
            std.posix.kill(-job.pid, .KILL) catch {};
        }
    }
};

const Job = struct {
    jobs: *Jobs,
    id: u32,
    agent_id: []const u8,
    command: []const u8,
    pid: std.posix.pid_t,
    output: Io.File,
    started: Io.Timestamp,
    call: sandbox.Call,
    task: Io.Future(void) = undefined,
    reader: Io.Future(bool) = undefined,
    /// Set once `adopt` commits, so `readAll` never touches `file` on a failed `adopt`.
    ready: Io.Event = .unset,
    drained: Io.Event = .unset,
    /// The end of the output, at most `max_kept` bytes.
    kept: std.ArrayList(u8) = .empty,
    /// Every byte of output so far, also those no longer kept.
    total: u64 = 0,
    /// Newline count seen so far, to start the spill file when lines pass the limit.
    lines: u64 = 0,
    /// Where the last read ended, in the count of `total`.
    read_to: u64 = 0,
    status: ?Jobs.Status = null,
    incomplete: bool = false,
    /// How long the job ran, once it ended.
    ended: ?Io.Duration = null,
    stopping: bool = false,
    /// Keeps all of a long output.
    file: ?OutputFile = null,

    fn deinit(self: *Job, gpa: Allocator) void {
        gpa.free(self.agent_id);
        gpa.free(self.command);
        if (self.file) |*file| {
            file.close(self.jobs.io);
            gpa.free(file.name);
        }
        self.kept.deinit(gpa);
        gpa.destroy(self);
    }

    fn append(self: *Job, bytes: []const u8) void {
        const jobs = self.jobs;
        jobs.mutex.lockUncancelable(jobs.io);
        defer jobs.mutex.unlock(jobs.io);
        self.lines += std.mem.countScalar(u8, bytes, '\n');
        self.kept.appendSlice(jobs.gpa, bytes) catch {
            if (self.file) |*file| {
                if (file.file != null) file.save(jobs.io, self.kept.items, bytes, self.total + bytes.len, false);
            }
            return;
        };
        self.total += bytes.len;
        // The bytes kept hold all of the output until long after it passes
        // what the text for the model keeps, so they can start the file.
        if (self.file) |*file| {
            const many_lines = self.lines > max_output_lines;
            file.save(jobs.io, self.kept.items, bytes, self.total, many_lines);
        }
        if (self.kept.items.len > max_kept) {
            @memmove(self.kept.items[0..max_read], self.kept.items[self.kept.items.len - max_read ..]);
            self.kept.shrinkRetainingCapacity(max_read);
        }
    }

    fn readAll(self: *Job) bool {
        const io = self.jobs.io;
        defer self.drained.set(io);
        self.ready.wait(io) catch return false;
        var buffer: [4096]u8 = undefined;
        while (true) {
            const size = self.output.readStreaming(io, &.{&buffer}) catch |err| return err == error.EndOfStream;
            self.append(buffer[0..size]);
        }
    }

    fn run(self: *Job) void {
        const io = self.jobs.io;
        var child: std.process.Child = .{
            .id = self.pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        const term = child.wait(io);
        // ziglint-ignore: Z026
        std.posix.kill(-self.pid, .KILL) catch {};
        // ziglint-ignore: Z026
        self.drained.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        const incomplete = !self.reader.cancel(io);
        self.output.close(io);
        if (self.file) |*file| {
            self.jobs.mutex.lockUncancelable(io);
            defer self.jobs.mutex.unlock(io);
            file.close(io);
        }
        self.finish(term, incomplete);
    }

    fn finish(self: *Job, term: std.process.Child.WaitError!std.process.Child.Term, incomplete: bool) void {
        const jobs = self.jobs;
        const io = jobs.io;
        self.call.end(io);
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
            self.incomplete = incomplete;
            const seconds = @as(f64, @floatFromInt(self.ended.?.nanoseconds)) / std.time.ns_per_s;
            const description = describe(&line_buffer, self.id, self.command, status, seconds);
            if (!incomplete) break :line description;
            const suffix = std.mem.print(
                line_buffer[description.len..],
                Jobs.incomplete_note,
                .{},
            ) catch break :line description;
            break :line line_buffer[0 .. description.len + suffix.len];
        };
        const ended = listener orelse return;
        ended.send(ended.ctx, self.agent_id, self.id, line);
        jobs.mutex.lockUncancelable(io);
        jobs.sending -= 1;
        jobs.mutex.unlock(io);
    }
};

test "job output compacts without losing readable bytes or changing the omitted count" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    var job: Job = .{
        .jobs = &jobs,
        .id = 1,
        .agent_id = "",
        .command = "",
        .pid = 0,
        .output = undefined,
        .started = Io.Clock.awake.now(testing.io),
        .call = .{},
    };
    defer job.kept.deinit(testing.allocator);
    // The fixture has no child process or worker for Jobs.deinit.
    var entries = [_]*Job{&job};
    jobs.jobs = .initBuffer(&entries);
    jobs.jobs.items = &entries;

    for ("abcde") |byte| {
        var chunk: [max_read / 2]u8 = @splat(byte);
        job.append(&chunk);
    }
    try testing.expect(job.kept.items.len <= 2 * max_read);
    const first = (try jobs.read(arena.allocator(), 1)).?;
    try testing.expectEqual(3 * max_read / 2, first.omitted);
    try testing.expectEqual(max_read, first.text.len);
    try testing.expect(std.mem.allEqual(u8, first.text[0 .. max_read / 2], 'd'));
    try testing.expect(std.mem.allEqual(u8, first.text[max_read / 2 ..], 'e'));

    job.append("next");
    const second = (try jobs.read(arena.allocator(), 1)).?;
    try testing.expectEqual(0, second.omitted);
    try testing.expectEqualStrings("next", second.text);

    var chunk: [max_read - 2]u8 = @splat('f');
    job.append("\u{20AC}");
    job.append(&chunk);
    const third = (try jobs.read(arena.allocator(), 1)).?;
    try testing.expectEqual(3, third.omitted);
    try testing.expectEqualSlices(u8, &chunk, third.text);

    job.append("a\xe2\x82");
    const head = (try jobs.read(arena.allocator(), 1)).?;
    try testing.expectEqual(0, head.omitted);
    try testing.expectEqualStrings("a", head.text);
    job.append("\xac");
    try testing.expectEqualStrings("\u{20AC}", (try jobs.read(arena.allocator(), 1)).?.text);
    job.append("\xe2");
    job.ended = .zero;
    try testing.expectEqualStrings("\xe2", (try jobs.read(arena.allocator(), 1)).?.text);
}

test "a job line cuts a long command between characters" {
    var buffer: [256]u8 = undefined;
    const xs: [79]u8 = @splat('x');
    const line = describe(&buffer, 1, xs ++ "\u{20AC}", .{ .exited = 0 }, 1);
    try std.testing.expectEqualStrings("job 1 (`" ++ xs ++ "\u{2026}`) ended with exit code 0 after 1.0s", line);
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
    } catch buffer[0..0];
}

//! The core as a child process of a client. The child's input and output are
//! one end of a socket pair, which carries the requests and the messages.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const owned = @import("../base/owned.zig");
const workaround = @import("../base/workaround.zig");
const extension = @import("../lua/extension.zig");
const protocol = @import("../protocol/protocol.zig");
const Message = protocol.Message;
const Request = protocol.Request;
const protocol_testing = @import("../protocol/testing.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const shims = @import("../sandbox/shims.zig");
const session_dirs = @import("../session/dirs.zig");
const Journal = @import("../session/Journal.zig");
const helpers = @import("../testing.zig");
const tools = @import("../tools/tools.zig");
const remote = @import("remote.zig");

pub const Child = struct {
    gpa: Allocator,
    io: Io,
    process: Locked(ProcessState),
    /// The client's end of the connection.
    connection: Io.net.Stream,
    stderr: ?Io.File,
    log: Locked(?Log),
    in: Io.net.Stream.Reader,
    out: Io.net.Stream.Writer,
    in_buffer: [4096]u8,
    out_buffer: [4096]u8,
    end: remote.ClientEnd,
    client: protocol.Sink(protocol.Delivery, .blocking),
    ended: protocol.Sink([]const u8, .blocking),
    errors: Tail,
    listening: Io.Future(void),
    reading: Io.Future(void),

    /// Grace period to wait for exit after closing stdin before killing (and
    /// for stdout/stderr EOF after exit).
    patience_ns: std.atomic.Value(i64) = .init(3 * std.time.ns_per_s),
    /// `listen` read the error output to its end.
    errors_read: Io.Event = .unset,
    /// `read` is done.
    done: Io.Event = .unset,

    /// The part of a core's log that starts at the byte `start`.
    const Log = struct { file: Io.File, start: u64 };

    const ProcessState = struct {
        child: std.process.Child,
        stopping: bool = false,
    };

    /// Starts the core in `cwd`. Null `environ` inherits the parent environment.
    /// After the last message to `client`, `ended` gets the last lines of stderr
    /// and of the log (see `followLog`), or why the client stopped reading the core.
    /// The receiver owns the text if it accepts it. `stop` frees the child.
    pub fn start(
        gpa: Allocator,
        io: Io,
        argv: []const []const u8,
        cwd: std.process.Child.Cwd,
        environ: ?*const std.process.Environ.Map,
        client: protocol.Sink(protocol.Delivery, .blocking),
        ended: protocol.Sink([]const u8, .blocking),
    ) !*Child {
        const self = try gpa.create(Child);
        errdefer gpa.destroy(self);

        const ours, const theirs = try socketPair();
        var process = std.process.spawn(io, .{
            .argv = argv,
            .cwd = cwd,
            .environ_map = environ,
            .stdin = .{ .file = theirs },
            .stdout = .{ .file = theirs },
            .stderr = .pipe,
        }) catch |err| {
            ours.close(io);
            theirs.close(io);
            return err;
        };
        theirs.close(io);
        // The child keeps the pipe, so that `wait` does not close a pipe
        // that a task reads.
        const stderr = process.stderr.?;
        process.stderr = null;
        errdefer killNow(&process, io);
        try self.connect(gpa, io, process, streamOf(ours.handle), stderr, client, ended);
        return self;
    }

    /// Talks to a core that runs already, on `connection`, which the child
    /// then owns. As `start`, without the error output.
    /// Takes ownership of `connection`.
    pub fn adopt(
        gpa: Allocator,
        io: Io,
        connection: Io.net.Stream,
        client: protocol.Sink(protocol.Delivery, .blocking),
        ended: protocol.Sink([]const u8, .blocking),
    ) !*Child {
        const self = gpa.create(Child) catch |err| {
            connection.close(io);
            return err;
        };
        errdefer gpa.destroy(self);
        const process: std.process.Child = .{
            .id = null,
            .thread_handle = undefined,
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        try self.connect(gpa, io, process, connection, null, client, ended);
        return self;
    }

    pub fn processId(self: *Child) ?std.process.Child.Id {
        return self.process.load(self.io).child.id;
    }

    /// Adds the end of what the core writes to its log at `path` from now on
    /// to the text for `ended`. Does nothing if a log is followed already or
    /// the file cannot be read.
    pub fn followLog(self: *Child, path: []const u8) void {
        const guard = self.log.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.* != null) return;
        const file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return;
        const length = file.length(self.io) catch {
            file.close(self.io);
            return;
        };
        guard.value.* = .{ .file = file, .start = length };
    }

    fn closeLog(self: *Child) void {
        if (self.log.load(self.io)) |log| log.file.close(self.io);
    }

    /// Makes `stop` reap the core of an adopted child, the process `id`,
    /// when it is a child of this process.
    pub fn claim(self: *Child, id: u32) void {
        if (id == 0) {
            return;
        }
        const pid = std.math.cast(std.process.Child.Id, id) orelse return;
        if (pid <= 0) {
            return;
        }
        const guard = self.process.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.stopping or guard.value.child.id != null) return;
        comptime workaround.recheckAfter(
            "0.17.1",
            "std.process.Child.wait treats ECHILD as a bug and cannot wait without blocking",
        );
        if (std.c.waitpid(pid, null, std.c.W.NOHANG) == 0) {
            guard.value.child.id = pid;
        }
    }

    /// Starts the tasks that read the core. Closes `connection` and `stderr`
    /// on failure.
    fn connect(
        self: *Child,
        gpa: Allocator,
        io: Io,
        process: std.process.Child,
        connection: Io.net.Stream,
        stderr: ?Io.File,
        client: protocol.Sink(protocol.Delivery, .blocking),
        ended: protocol.Sink([]const u8, .blocking),
    ) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .process = .init(.{ .child = process }),
            .connection = connection,
            .stderr = stderr,
            .log = .init(null),
            .in = undefined,
            .out = undefined,
            .in_buffer = undefined,
            .out_buffer = undefined,
            .end = undefined,
            .client = client,
            .ended = ended,
            .errors = .{},
            .listening = undefined,
            .reading = undefined,
        };
        self.in = connection.reader(io, &self.in_buffer);
        self.out = connection.writer(io, &self.out_buffer);
        self.end = .{ .gpa = gpa, .io = io, .out = &self.out.interface };
        var listening = false;
        errdefer {
            // A process that the child started can keep the error output open.
            if (listening) self.listening.cancel(io);
            connection.close(io);
            if (stderr) |file| file.close(io);
        }
        self.listening = try io.concurrent(listen, .{self});
        listening = true;
        self.reading = try io.concurrent(read, .{self});
    }

    /// Request sink for the client. Call from one task at a time; invalid after `stop`.
    pub fn sink(self: *Child) protocol.Sink(Request, .blocking) {
        return self.end.sink();
    }

    /// The last lines that the core wrote to its error output. Complete
    /// after `ended` got its text; call it from the task that reads that.
    pub fn lastOutput(self: *const Child) []const u8 {
        return self.errors.summary(8);
    }

    fn patience(self: *const Child) Io.Duration {
        return .fromNanoseconds(self.patience_ns.load(.acquire));
    }

    fn setPatience(self: *Child, duration: Io.Duration) void {
        std.debug.assert(duration.nanoseconds >= 0);
        self.patience_ns.store(@intCast(duration.nanoseconds), .release);
    }

    /// Ends the input of the core, waits until the core ended and frees the
    /// child. Kills a core that does not end.
    pub fn stop(self: *Child) void {
        const io = self.io;
        self.hangUp();
        self.reap();
        // A process that the core started can keep the output open.
        // ziglint-ignore: Z026
        self.done.waitTimeout(io, .{ .duration = .{ .raw = self.patience(), .clock = .awake } }) catch {};
        self.reading.cancel(io);
        self.connection.close(io);
        if (self.stderr) |file| file.close(io);
        self.closeLog();
        self.end.deinit();
        self.gpa.destroy(self);
    }

    /// Closes the connection to the core without killing it, letting the core
    /// decide its own lifetime (exiting if alone, or staying alive for other
    /// attached clients). Reaps the process non-blockingly if it already exited.
    pub fn disconnect(self: *Child) void {
        const io = self.io;
        self.hangUp();
        self.reading.cancel(io);
        self.listening.cancel(io);
        self.connection.close(io);
        if (self.stderr) |file| file.close(io);
        self.closeLog();
        if (self.process.inner.child.id) |pid| {
            _ = std.c.waitpid(pid, null, std.c.W.NOHANG);
        }
        self.end.deinit();
        self.gpa.destroy(self);
    }

    /// Closes the write half of the core socket while keeping reads open.
    fn hangUp(self: *Child) void {
        // ziglint-ignore: Z026
        self.connection.shutdown(self.io, .send) catch {};
    }

    fn reap(self: *Child) void {
        const io = self.io;
        const id = blk: {
            const guard = self.process.lock(io);
            defer guard.unlock(io);
            guard.value.stopping = true;
            break :blk guard.value.child.id;
        };
        if (id == null) return;
        const Done = union(enum) {
            exited: std.process.Child.WaitError!std.process.Child.Term,
            late: Io.Cancelable!void,
        };
        var buffer: [2]Done = undefined;
        var select: Io.Select(Done) = .init(io, &buffer);
        select.concurrent(.exited, std.process.Child.wait, .{ &self.process.inner.child, io }) catch {
            killNow(&self.process.inner.child, io);
            return;
        };
        const timed = if (select.concurrent(.late, Io.sleep, .{ io, self.patience(), .awake })) |_| true else |_| false;
        var reaped = if (!timed) false else if (select.await()) |first| switch (first) {
            .exited => |result| result != error.Canceled,
            .late => false,
        } else |_| false;
        while (select.cancel()) |pending| switch (pending) {
            .exited => |result| if (result != error.Canceled) {
                reaped = true;
            },
            .late => {},
        };
        if (reaped) return;
        self.process.inner.child.id = id;
        killNow(&self.process.inner.child, io);
    }

    fn listen(self: *Child) void {
        defer self.errors_read.set(self.io);
        // ziglint-ignore: Z026
        if (self.stderr) |file| self.errors.fill(self.io, file) catch {};
    }

    fn read(self: *Child) void {
        const io = self.io;
        defer self.done.set(io);
        const failure: ?[]const u8 = if (self.end.pump(
            &self.in.interface,
            self.client,
        )) |_| null else |err| switch (err) {
            error.Untrusted => "the core sent a line that this client cannot read",
            error.ReadFailed => if (self.in.err != null and self.in.err.? == error.Canceled) {
                // `stop` stopped waiting for the output; no one waits for the end any more.
                _ = self.listening.cancel(io);
                return;
            } else "cannot read what the core sends",
            error.OutOfMemory => "out of memory while reading what the core sends",
        };
        if (failure) |reason| {
            // The core may keep running, so report to the client now that the connection
            // ended, with what the core wrote about its problems so far.
            _ = self.listening.cancel(io);
            self.report(reason);
            // ziglint-ignore: Z026
            _ = self.in.interface.discardRemaining() catch {};
            return;
        }
        // A core that waits for room in its output could not end.
        // ziglint-ignore: Z026
        _ = self.in.interface.discardRemaining() catch {};
        // A process that the core started can keep the error output open.
        // ziglint-ignore: Z026
        self.errors_read.waitTimeout(io, .{ .duration = .{ .raw = self.patience(), .clock = .awake } }) catch {};
        _ = self.listening.cancel(io);
        self.report("");
    }

    /// Reports `reason` along with trailing stderr and log lines to `ended`.
    fn report(self: *Child, reason: []const u8) void {
        var logged: Tail = .{};
        if (self.log.load(self.io)) |log| logged.fillFrom(self.io, log.file, log.start);
        const full_stderr = self.errors.full();
        if (full_stderr.len > 0) logging.writeFileOnly(.err, .child, "core stderr:\n{s}", .{full_stderr});
        const full_log = logged.full();
        if (full_log.len > 0) logging.writeFileOnly(.err, .child, "core log:\n{s}", .{full_log});
        var parts: [3][]const u8 = undefined;
        var count: usize = 0;
        for ([_][]const u8{ reason, self.lastOutput(), logged.summary(8) }) |part| {
            if (part.len == 0) continue;
            parts[count] = part;
            count += 1;
        }
        const text = std.mem.join(self.gpa, "\n", parts[0..count]) catch &.{};
        if (!self.ended.send(text)) self.gpa.free(text);
    }
};

/// Suppresses SIGPIPE on socket writes on Darwin; no-op on pipes or other OSes.
pub fn noSigpipe(fd: std.c.fd_t) void {
    if (builtin.os.tag.isDarwin()) {
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

/// A stream on the connected socket `handle`.
pub fn streamOf(handle: Io.net.Socket.Handle) Io.net.Stream {
    return .{ .socket = .{ .handle = handle, .address = .{ .ip4 = .loopback(0) } } };
}

/// The two ends of a connected Unix stream socket, closed on exec.
fn socketPair() ![2]Io.File {
    // std.Io.net.Socket.createPair has no Unix family; use std once it does.
    const atomic = !builtin.os.tag.isDarwin();
    var fds: [2]std.c.fd_t = undefined;
    const kind = std.c.SOCK.STREAM | if (atomic) std.c.SOCK.CLOEXEC else 0;
    if (std.c.socketpair(std.c.AF.UNIX, kind, 0, &fds) != 0) {
        return error.SystemResources;
    }
    if (!atomic) {
        for (fds) |fd| {
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) {
                for (fds) |end| _ = std.c.close(end);
                return error.SystemResources;
            }
        }
    }
    for (fds) |fd| noSigpipe(fd);
    return .{
        .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
        .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
    };
}

/// Immediately kills and reaps `process` (including processes ignoring SIGTERM).
pub fn killNow(process: *std.process.Child, io: Io) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // ziglint-ignore: Z026
    std.posix.kill(process.id.?, .KILL) catch {};
    // ziglint-ignore: Z026
    _ = process.wait(io) catch {};
}

/// The end of a stream of text.
pub const Tail = struct {
    buffer: [2 * keep]u8 = undefined,
    length: usize = 0,

    const keep = 8192;

    /// Reads `file` until it ends.
    pub fn fill(tail: *Tail, io: Io, file: Io.File) Io.File.Reader.Error!void {
        while (true) {
            if (tail.length == tail.buffer.len) {
                @memmove(tail.buffer[0..keep], tail.buffer[tail.buffer.len - keep ..]);
                tail.length = keep;
            }
            const size = file.readStreaming(io, &.{tail.buffer[tail.length..]}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            tail.length += size;
        }
    }

    /// Reads the end of `file`, but nothing before the byte `start`.
    fn fillFrom(tail: *Tail, io: Io, file: Io.File, start: u64) void {
        const length = file.length(io) catch return;
        const from = @max(start, length -| tail.buffer.len);
        tail.length = file.readPositionalAll(io, &tail.buffer, from) catch 0;
    }

    fn full(tail: *const Tail) []const u8 {
        return std.mem.trim(u8, tail.buffer[0..tail.length], &std.ascii.whitespace);
    }

    /// For panic traces, returns `count` lines starting at the panic line so the
    /// failure message and top frames are preserved; otherwise returns the last
    /// `count` lines.
    pub fn summary(tail: *const Tail, count: usize) []const u8 {
        const text = tail.full();
        if (std.mem.findLast(u8, text, "panic:")) |pos| {
            const line_start = if (std.mem.findScalarLast(u8, text[0..pos], '\n')) |nl| nl + 1 else 0;
            var end = line_start;
            var lines: usize = 0;
            while (end < text.len and lines < count) : (lines += 1) {
                end = std.mem.findScalarPos(u8, text, end, '\n') orelse return text[line_start..];
                end += 1;
            }
            return std.mem.trimEnd(u8, text[line_start..end], &std.ascii.whitespace);
        }
        return tail.lastLines(count);
    }

    /// The last `count` lines, without the white space around them.
    fn lastLines(tail: *const Tail, count: usize) []const u8 {
        const text = tail.full();
        var start = text.len;
        for (0..count) |_| {
            start = std.mem.findScalarLast(u8, text[0..start], '\n') orelse return text;
        }
        return text[start + 1 ..];
    }
};

const testing = std.testing;
const Messages = protocol_testing.EventLog(Message);

/// The root agent's id, from the last attach response in `messages`.
fn rootId(messages: *Messages) ![]const u8 {
    try messages.waitFor(.response, 1);
    var id: ?[]const u8 = null;
    for (messages.events.items) |event| switch (event) {
        .response => |response| switch (response.outcome) {
            .result => |result| if (result == .attach) {
                id = result.attach.snapshot.session.id;
            },
            .err => {},
        },
        else => {},
    };
    return id orelse error.TestUnexpectedResult;
}

/// A prompt for the root agent.
fn promptFor(messages: *Messages, text: []const u8) !@FieldType(Request.Method, "prompt_send") {
    const agent = try testing.allocator.dupe(u8, try rootId(messages));
    errdefer testing.allocator.free(agent);
    return .{ .agent = agent, .text = try testing.allocator.dupe(u8, text) };
}

/// Waits for the attach response, subscribes to and replays the root agent
/// with ids outside the normal request sequence, and waits for `replay_ended`.
fn subscribeRoot(core: protocol.Sink(Request, .blocking), messages: *Messages) !void {
    const id = try rootId(messages);
    const ends = messages.count(.replay_ended);
    const sub: Request.Method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } };
    try testing.expect(
        core.send(.{ .id = std.math.maxInt(protocol.RequestId) - 1, .method = sub }),
    );
    const rep: Request.Method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } };
    try testing.expect(
        core.send(.{ .id = std.math.maxInt(protocol.RequestId), .method = rep }),
    );
    try messages.waitFor(.replay_ended, ends + 1);
}

fn tailOf(text: []const u8) Tail {
    var tail: Tail = .{};
    @memcpy(tail.buffer[0..text.len], text);
    tail.length = text.len;
    return tail;
}

test "the last lines of a tail leave out earlier lines and the white space around" {
    try testing.expectEqualStrings("", tailOf("").lastLines(2));
    try testing.expectEqualStrings("", tailOf("\n\n").lastLines(2));
    try testing.expectEqualStrings("one", tailOf("one\n").lastLines(2));
    try testing.expectEqualStrings("one\ntwo", tailOf("one\ntwo\n").lastLines(2));
    try testing.expectEqualStrings("two\nthree", tailOf("one\ntwo\nthree\n\n").lastLines(2));
    try testing.expectEqualStrings("three", tailOf("one\ntwo\nthree").lastLines(1));
}

test "tail summary keeps panic header and top frames instead of trailing pthread lines" {
    const trace =
        \\2026-12-02T00:00:00.000Z info http: ok
        \\thread 42 panic: reached unreachable code
        \\src/foo.zig:10:5: in bar
        \\    unreachable;
        \\src/foo.zig:20:5: in baz
        \\std/Io/Threaded.zig:555:22: in start
        \\std/Io/Threaded.zig:1845:29: in worker
        \\__pthread_exit
    ;
    const expected =
        \\thread 42 panic: reached unreachable code
        \\src/foo.zig:10:5: in bar
        \\    unreachable;
        \\src/foo.zig:20:5: in baz
    ;
    try testing.expectEqualStrings(expected, tailOf(trace).summary(4));
}

test "a tail keeps the end of a long stream" {
    const io = testing.io;
    const pipe: remote.TestPipe = try .open();
    defer pipe.read.close(io);
    var tail: Tail = .{};
    var filling = try io.concurrent(Tail.fill, .{ &tail, io, pipe.read });

    var buffer: [256]u8 = undefined;
    var writer = pipe.write.writerStreaming(io, &buffer);
    for (0..2000) |index| {
        try writer.interface.print("line {d}\n", .{index});
    }
    try writer.interface.flush();
    pipe.write.close(io);
    try filling.await(io);

    try testing.expectEqualStrings("line 1998\nline 1999", tail.lastLines(2));
}

/// Keeps the text that a child reports when its core ended.
const Ending = struct {
    io: Io,
    happened: Io.Event = .unset,
    text: ?[]const u8 = null,

    fn deinit(self: *Ending) void {
        if (self.text) |text| testing.allocator.free(text);
        self.* = undefined;
    }

    fn sink(self: *Ending) protocol.Sink([]const u8, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, text: []const u8) bool {
        const self: *Ending = @ptrCast(@alignCast(ctx));
        self.text = text;
        self.happened.set(self.io);
        return true;
    }

    fn wait(self: *Ending) ![]const u8 {
        try self.happened.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        return self.text.?;
    }
};

test "a core that does not end after its input closed is killed and reaped once its time is up" {
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ "/bin/sh", "-c", "trap '' TERM; exec sleep 20" },
        .inherit,
        null,
        messages.deliveries(),
        ending.sink(),
    );
    child.setPatience(.fromMilliseconds(100));
    const pid = child.process.inner.child.id.?;
    const started: Io.Timestamp = .now(testing.io, .awake);

    child.stop();

    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 10);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

/// An io whose tasks of a group fail to start after `left` of them.
const LimitedIo = struct {
    var vtable: Io.VTable = undefined;
    var inner: *const Io.VTable = undefined;
    var left: usize = 0;

    fn io(base: Io, calls: usize) Io {
        inner = base.vtable;
        vtable = base.vtable.*;
        vtable.groupConcurrent = groupConcurrent;
        left = calls;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn groupConcurrent(
        userdata: ?*anyopaque,
        group: *Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (*const anyopaque) void,
    ) Io.ConcurrentError!void {
        if (left == 0) return error.ConcurrencyUnavailable;
        left -= 1;
        return inner.groupConcurrent(userdata, group, context, context_alignment, start);
    }
};

test "a core whose stop cannot start a timer is killed and reaped at once" {
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    // In `stop`, the wait starts; the timer does not.
    const child = try Child.start(
        testing.allocator,
        LimitedIo.io(testing.io, 1),
        &.{ "/bin/sh", "-c", "trap '' TERM; exec sleep 20" },
        .inherit,
        null,
        messages.deliveries(),
        ending.sink(),
    );
    const pid = child.process.inner.child.id.?;
    const started: Io.Timestamp = .now(testing.io, .awake);

    child.stop();

    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 10);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

/// Kills the process whose id the file at `path` holds.
fn killListed(io: Io, dir: Io.Dir, path: []const u8) !void {
    const text = try dir.readFileAlloc(io, path, testing.allocator, .limited(32));
    defer testing.allocator.free(text);
    // ziglint-ignore: Z026
    std.posix.kill(try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10), .KILL) catch {};
}

test "exited core reports stderr even while child keeps stderr open" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ "/bin/sh", "-c", "echo boom >&2; sleep 30 >/dev/null & echo $! > pid; read -r _; exit 0" },
        .{ .dir = tmp.dir },
        null,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    defer killListed(testing.io, tmp.dir, "pid") catch {};
    child.setPatience(.fromMilliseconds(100));
    child.hangUp();

    try testing.expectEqualStrings("boom", try ending.wait());
}

test "stop gives up on held stdout without reporting an unexpected end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ "/bin/sh", "-c", "sleep 30 2>/dev/null & echo $! > pid; exit 0" },
        .{ .dir = tmp.dir },
        null,
        messages.deliveries(),
        ending.sink(),
    );
    defer killListed(testing.io, tmp.dir, "pid") catch {};
    child.setPatience(.fromMilliseconds(100));
    const started: Io.Timestamp = .now(testing.io, .awake);

    child.stop();

    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 10);
    try testing.expectEqual(null, ending.text);
}

fn builtJig(io: Io) ![:0]const u8 {
    return helpers.builtJig(testing.allocator, io);
}

const TestCore = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: helpers.TempDir,
    environ: std.process.Environ.Map = undefined,
    exe: [:0]const u8 = "",
    messages: Messages = undefined,
    ending: Ending = undefined,
    child: ?*Child = null,

    fn init(self: *TestCore, io: Io) !void {
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.tmp = try .init(io);
        errdefer self.tmp.cleanup();
        self.environ = try self.tmp.env(self.arena());
        self.exe = try builtJig(io);
        self.messages = .{ .io = io, .skip = protocol_testing.isState };
        self.ending = .{ .io = io };
        self.child = null;
    }

    fn arena(self: *TestCore) Allocator {
        return self.arena_state.allocator();
    }

    fn writeInit(self: *TestCore, data: []const u8) !void {
        try self.tmp.dir.createDirPath(self.tmp.io, "jig");
        try self.tmp.dir.writeFile(self.tmp.io, .{ .sub_path = "jig/init.lua", .data = data });
    }

    fn start(self: *TestCore, args: []const []const u8) !void {
        const argv = try self.arena().alloc([]const u8, args.len + 1);
        argv[0] = self.exe;
        @memcpy(argv[1..], args);
        self.child = try Child.start(
            testing.allocator,
            self.tmp.io,
            argv,
            .{ .dir = self.tmp.dir },
            &self.environ,
            self.messages.deliveries(),
            self.ending.sink(),
        );
    }

    fn stop(self: *TestCore) void {
        if (self.child) |c| {
            self.child = null;
            c.stop();
        }
    }

    fn attachAndRun(self: *TestCore, prompt: []const u8) !void {
        const core = self.child.?.sink();
        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
        try subscribeRoot(core, &self.messages);
        const method: Request.Method = .{ .prompt_send = try promptFor(&self.messages, prompt) };
        try testing.expect(core.send(.{ .id = 1, .method = method }));
        try self.messages.waitForRunEnds(1);
    }

    fn deinit(self: *TestCore) void {
        self.stop();
        self.ending.deinit();
        self.messages.deinit();
        if (self.exe.len > 0) testing.allocator.free(self.exe);
        self.tmp.cleanup();
        self.arena_state.deinit();
        self.* = undefined;
    }
};

test "the built jig serve --stdio leads its own session" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" });
    try tc.attachAndRun("ping");
    const pid = tc.child.?.process.inner.child.id orelse return error.TestUnexpectedResult;
    try testing.expectEqual(pid, getsid(pid));
}

extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;

test "the built jig serve --stdio is a core that answers a prompt and ends on stop" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" });
    try tc.attachAndRun("ping");
    try testing.expectEqualStrings(
        "fake/fake",
        tc.messages.events.items[0].response.outcome.result.attach.snapshot.session.model,
    );
    try testing.expectEqualStrings("pong", try tc.messages.text(tc.arena()));

    try testing.expect(tc.child.?.sink().send(.{ .id = 2, .method = .stop }));
    try tc.messages.waitFor(.response, 5);
    try testing.expectEqual(
        protocol.Response{ .id = 2, .outcome = .{ .result = .stop } },
        tc.messages.events.items[tc.messages.events.items.len - 1].response,
    );
    try testing.expectEqualStrings("", try tc.ending.wait());
    tc.stop();
}

/// A client on a core's socket. Do not move it after `init`.
const SocketClient = struct {
    io: Io,
    stream: Io.net.Stream,
    in_buffer: [4096]u8 = undefined,
    out_buffer: [4096]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    end: remote.ClientEnd = undefined,
    pumping: Io.Future(remote.ReadError!void) = undefined,
    next_id: protocol.RequestId = 1,

    /// Connects to the socket at `path`, which a starting core may not have
    /// made yet, and passes the core's messages to `messages`.
    fn init(self: *SocketClient, io: Io, path: []const u8, messages: *Messages) !void {
        const address = try runtime.unixAddress(path);
        const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
        const stream = while (true) break address.connect(io) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => {
                if (Io.Clock.awake.now(io).compare(.gt, deadline)) return err;
                try Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        self.* = .{ .io = io, .stream = stream };
        self.reader = stream.reader(io, &self.in_buffer);
        self.writer = stream.writer(io, &self.out_buffer);
        self.end = .{ .gpa = testing.allocator, .io = io, .out = &self.writer.interface };
        self.pumping = try io.concurrent(
            remote.ClientEnd.pump,
            .{ &self.end, &self.reader.interface, messages.deliveries() },
        );
    }

    fn send(self: *SocketClient, method: Request.Method) !void {
        defer self.next_id += 1;
        if (!self.end.sink().send(.{ .id = self.next_id, .method = method })) return error.Closed;
    }

    fn deinit(self: *SocketClient) void {
        const io = self.io;
        // ziglint-ignore: Z026
        self.stream.shutdown(io, .both) catch {};
        // ziglint-ignore: Z026
        _ = self.pumping.cancel(io) catch {};
        self.end.deinit();
        self.stream.close(io);
        self.* = undefined;
    }
};

/// The socket path of the core serving session `id`.
fn socketOf(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, id: []const u8) ![]const u8 {
    const root = try runtime.rootPath(arena, io, environ, id);
    return Io.Dir.path.join(arena, &.{ root, runtime.socket_name });
}

/// Polls until a live core appears under `environ`'s runtime parent and returns its socket path.
fn waitForSocket(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) ![]const u8 {
    const parent = try runtime.runtimeParent(arena, io, environ);
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    while (true) {
        const cores = try runtime.liveCores(arena, io, parent);
        if (cores.len > 0) return cores[0].socket;
        if (Io.Clock.awake.now(io).compare(.gt, deadline)) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

test "a second client finds a core by its session and gets its transcript through the core's socket" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const arena = tc.arena();
    var watcher: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer watcher.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-init", "--model", "fake" });
    const core = tc.child.?.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const id = try arena.dupe(u8, try rootId(&tc.messages));

    const parent = try runtime.runtimeParent(arena, testing.io, &tc.environ);
    var client: SocketClient = undefined;
    try client.init(testing.io, (try runtime.liveSocket(arena, testing.io, parent, id)).?, &watcher);
    defer client.deinit();
    try client.send(.{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try client.send(.{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try watcher.waitFor(.replay_ended, 1);

    try testing.expect(core.send(.{ .id = 1, .method = .{ .prompt_send = try promptFor(&tc.messages, "ping") } }));
    try watcher.waitForRunEnds(1);
    try testing.expectEqualStrings("pong", try watcher.text(arena));
}

test "a core spawned with a client runs for a UI on its socket after that client hangs up" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const arena = tc.arena();
    var watcher: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer watcher.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-init", "--model", "fake" });
    const core = tc.child.?.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const id = try arena.dupe(u8, try rootId(&tc.messages));

    var client: SocketClient = undefined;
    try client.init(testing.io, try socketOf(arena, testing.io, &tc.environ, id), &watcher);
    var connected = true;
    defer if (connected) client.deinit();
    try client.send(.{ .attach = .{ .version = protocol.version } });
    try watcher.waitFor(.response, 1);
    tc.child.?.hangUp();

    try client.send(.{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try client.send(.{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try watcher.waitFor(.replay_ended, 1);
    try client.send(.{ .prompt_send = .{
        .agent = try testing.allocator.dupe(u8, id),
        .text = try testing.allocator.dupe(u8, "ping"),
    } });
    try watcher.waitForRunEnds(1);
    try testing.expectEqualStrings("pong", try watcher.text(arena));
    try testing.expect(!tc.ending.happened.isSet());

    client.deinit();
    connected = false;
    _ = try tc.ending.wait();
}

test "Child.disconnect leaves a core running for another attached client" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const environ = try tmp.env(arena);
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var watcher: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer watcher.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    var disconnected = false;
    defer if (!disconnected) child.stop();
    const pid = child.process.inner.child.id.?;
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const id = try arena.dupe(u8, try rootId(&messages));

    var client: SocketClient = undefined;
    try client.init(testing.io, try socketOf(arena, testing.io, &environ, id), &watcher);
    defer client.deinit();
    try client.send(.{ .attach = .{ .version = protocol.version } });
    try watcher.waitFor(.response, 1);

    // Disconnect without killing or sending stop; the core keeps serving `client`.
    child.disconnect();
    disconnected = true;

    try client.send(.{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try client.send(.{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try watcher.waitFor(.replay_ended, 1);
    try client.send(.{ .prompt_send = .{
        .agent = try testing.allocator.dupe(u8, id),
        .text = try testing.allocator.dupe(u8, "ping"),
    } });
    try watcher.waitForRunEnds(1);
    try testing.expectEqualStrings("pong", try watcher.text(arena));

    // Stop the core cleanly via the remaining client and reap it.
    try client.send(.stop);
    try watcher.waitFor(.response, 4);
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited == pid or waited < 0) break;
    }
}

test "the built jig serve runs without a client until a stop" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const environ = try tmp.env(arena);
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var first: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer first.deinit();
    var second: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer second.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--no-init", "--model", "fake" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    const path = try waitForSocket(arena, testing.io, &environ);

    {
        var client: SocketClient = undefined;
        try client.init(testing.io, path, &first);
        defer client.deinit();
        try client.send(.{ .attach = .{ .version = protocol.version } });
        try first.waitFor(.response, 1);
        try client.send(.detach);
        try first.waitFor(.response, 2);
    }
    var client: SocketClient = undefined;
    try client.init(testing.io, path, &second);
    defer client.deinit();
    try client.send(.{ .attach = .{ .version = protocol.version } });
    try second.waitFor(.response, 1);
    try testing.expect(!ending.happened.isSet());
    try client.send(.stop);
    try testing.expectEqualStrings("", try ending.wait());
}

test "a core that cannot start reports why" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-init", "--session", "nope" });
    try testing.expectStringStartsWith(try tc.ending.wait(), "cannot continue session nope");
}

test "a core with an unknown --model reports the known models and exits" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "nosuch" });
    try testing.expectStringStartsWith(try tc.ending.wait(), "unknown model nosuch; known models: ");
}

test "the built jig with --log-dir writes one file for each session and keeps startup errors on stderr" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const environ = try tmp.env(arena);
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);

    const failed = try std.process.run(arena, testing.io, .{
        .argv = &.{ exe, "serve", "--stdio", "--no-init", "--log-dir", "logs", "--session", "nope" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, failed.term);
    try testing.expectStringStartsWith(failed.stderr, "cannot continue session nope");

    var names: [2][]const u8 = undefined;
    for (&names) |*name| {
        var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
        defer messages.deinit();
        var ending: Ending = .{ .io = testing.io };
        defer ending.deinit();
        const child = try Child.start(
            testing.allocator,
            testing.io,
            &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake", "--log-dir", "logs" },
            .{ .dir = tmp.dir },
            &environ,
            messages.deliveries(),
            ending.sink(),
        );
        defer child.stop();
        try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
        try messages.waitFor(.response, 1);
        const session = messages.events.items[0].response.outcome.result.attach.snapshot.session;
        name.* = try arena.print("logs/{s}.log", .{session.id});
        try tmp.dir.access(testing.io, name.*, .{});
    }
    try testing.expect(!std.mem.eql(u8, names[0], names[1]));

    const bad = try std.process.run(arena, testing.io, .{
        .argv = &.{ exe, "serve", "--stdio", "--log-dir", "logs", "--bogus" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
    });
    try testing.expectStringStartsWith(bad.stderr, "unknown argument: --bogus");

    const outside = try std.process.run(arena, testing.io, .{
        .argv = &.{ exe, "--stdio", "--no-init" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, outside.term);
    try testing.expectStringStartsWith(outside.stderr, "unknown argument: --stdio");
}

test "the built jig ends when the client hangs up" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const environ = try tmp.env(arena_state.allocator());
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    child.hangUp();

    try testing.expectEqualStrings("", try ending.wait());
}

test "resuming a saved session with title and usage exits with no allocator leaks" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const environ = try tmp.env(arena);
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);

    const sessions_root = try session_dirs.root(arena, &environ);
    const sdir = try session_dirs.openDir(testing.io, sessions_root, tmp.path());
    defer sdir.close(testing.io);
    const sid = "20261202T180000-01234567";
    var journal: Journal = undefined;
    try journal.create(testing.io, sdir, sid, tmp.path());
    _ = try journal.user(.{ .text = "hello" }, 0);
    _ = try journal.assistant("fake/fake", .{ .text = "hi", .tool_calls = &.{} }, &.{}, 0);
    try journal.usage("fake/fake", .{ .input = 10, .output = 5 });
    try journal.selection("fake/fake", .medium);
    try journal.setTitle("Resumed session title for leak test");
    journal.close();

    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--stdio", "--no-init", "--session", sid, "--model", "fake" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    _ = try rootId(&messages);
    child.hangUp();

    try testing.expectEqualStrings("", try ending.wait());

    const log_path = try logging.defaultPath(arena, &environ);
    const log_text = try Io.Dir.cwd().readFileAlloc(testing.io, log_path, arena, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, log_text, sid) != null);
    try testing.expect(std.mem.find(u8, log_text, "core: start cwd=") != null);
}

test "serve resumes automatically when journal ends with a restart record" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const environ = try tmp.env(arena);
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);

    const sessions_root = try session_dirs.root(arena, &environ);
    const sdir = try session_dirs.openDir(testing.io, sessions_root, tmp.path());
    defer sdir.close(testing.io);
    const sid = "20261202T191000-01234567";
    var journal: Journal = undefined;
    try journal.create(testing.io, sdir, sid, tmp.path());
    _ = try journal.user(.{ .text = "hello" }, 0);
    _ = try journal.assistant("fake/fake", .{
        .text = "",
        .tool_calls = &.{.{ .id = "c1", .name = "echo", .args_json = "{}" }},
    }, &.{}, 0);
    _ = try journal.toolResult("c1", false, .{}, try tools.content.plainBody(arena, "ok"), 0);
    try journal.restart(true, null, &.{});
    journal.close();

    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--stdio", "--no-init", "--session", sid, "--model", "fake" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const root = try rootId(&messages);
    const sub_id = try testing.allocator.dupe(u8, root);
    try testing.expect(child.sink().send(.{ .id = 1, .method = .{ .subscribe = .{ .agent = sub_id } } }));
    const rep_id = try testing.allocator.dupe(u8, root);
    try testing.expect(child.sink().send(.{ .id = 2, .method = .{ .replay = .{ .agent = rep_id } } }));
    try messages.waitFor(.replay_ended, 1);

    // Wait for the resumed turn's reply to be recorded in the journal (either before or after replay).
    const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (true) {
        messages.collect();
        const text = try messages.text(arena);
        if (text.len > 0) break;
        if (Io.Clock.awake.now(testing.io).nanoseconds >= deadline.nanoseconds) return error.Timeout;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    child.hangUp();
    try testing.expectEqualStrings("", try ending.wait());
}

test "adopted core answers requests and stop reaps its PID" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const environ = try tmp.env(arena_state.allocator());
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    const ours, const theirs = try socketPair();
    var ours_owned = true;
    defer if (ours_owned) ours.close(testing.io);
    var process = std.process.spawn(testing.io, .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
        .stdin = .{ .file = theirs },
        .stdout = .{ .file = theirs },
    }) catch |err| {
        theirs.close(testing.io);
        return err;
    };
    theirs.close(testing.io);
    var claimed = false;
    defer if (!claimed) killNow(&process, testing.io);
    const pid = process.id.?;
    ours_owned = false;
    const child = try Child.adopt(
        testing.allocator,
        testing.io,
        streamOf(ours.handle),
        messages.deliveries(),
        ending.sink(),
    );
    var stopped = false;
    defer if (!stopped) child.stop();
    child.claim(0);
    try testing.expectEqual(@as(?std.process.Child.Id, null), child.process.inner.child.id);
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const sid = try rootId(&messages);
    const root = try runtime.rootPath(arena_state.allocator(), testing.io, &environ, sid);
    const file_pid = runtime.readPid(testing.io, root).?;
    try testing.expectEqual(@as(u32, @intCast(pid)), file_pid);

    child.claim(file_pid);
    claimed = true;
    stopped = true;
    child.stop();
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
}

/// Answers the attach request of one client on `server` and reads until the
/// client hangs up.
fn serveAttach(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    _ = try reader.interface.takeDelimiterInclusive('\n');
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    const outcome: protocol.Response.Outcome = .{ .result = .{ .attach = .{
        .snapshot = .{
            .session = .{ .id = "s1", .model = "", .cwd = "/" },
        },
    } } };
    try wire.writeMessage(&writer.interface, .{ .response = .{ .id = 0, .outcome = outcome } });
    try writer.interface.flush();
    _ = try reader.interface.discardRemaining();
}

fn checkAdopt(io: Io, dir: []const u8) !void {
    var path: [Io.net.UnixAddress.max_len]u8 = undefined;
    const address = try runtime.unixAddress(try std.mem.print(&path, "{s}/sock", .{dir}));
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveAttach, .{ io, &server });
    defer serving.cancel(io) catch {};
    var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = io };
    defer ending.deinit();

    const stream = try address.connect(io);
    const child = try Child.adopt(testing.allocator, io, stream, messages.deliveries(), ending.sink());
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try testing.expectEqualStrings("s1", try rootId(&messages));
    child.stop();
    try serving.await(io);
}

test "an adopted core on a Unix socket answers and sees the client hang up on stop" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkAdopt);
}

test "a core that ends reports only what it added to its log since the client followed it" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const log = try Io.Dir.path.join(testing.allocator, &.{ tmp.path(), "core.log" });
    defer testing.allocator.free(log);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "core.log", .data = "panic: of an earlier core\n" });
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ "/bin/sh", "-c", "read -r _; echo 'panic: of this core' >> core.log" },
        .{ .dir = tmp.dir },
        null,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    child.followLog(log);
    child.hangUp();

    try testing.expectEqualStrings("panic: of this core", try ending.wait());
}

test "built jig starts without key, reports notice and refuses prompts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const exe = try builtJig(testing.io);
    defer testing.allocator.free(exe);
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "jig");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.providers["hosted"] = { url = "https://llm.example/v1", models = { big = {} } }
        \\jig.auth["hosted"] = { env = "HOSTED_API_KEY" }
    });
    const environ = try tmp.env(arena_state.allocator());

    var messages: Messages = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        testing.io,
        &.{ exe, "serve", "--stdio", "--no-session", "--model", "hosted/big" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    const core = child.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try subscribeRoot(core, &messages);
    try testing.expectEqualStrings("", messages.events.items[0].response.outcome.result.attach.snapshot.session.model);
    try testing.expectEqualStrings(
        "No models available.",
        messages.events.items[2].notice.text(),
    );
    try testing.expectEqualStrings(
        "the model hosted/big cannot be used: the provider hosted is not available: " ++
            "HOSTED_API_KEY is not set; set it or run `jig auth login hosted`",
        messages.events.items[3].notice.text(),
    );
    try testing.expect(
        core.send(
            .{ .id = 1, .method = .{ .prompt_send = try promptFor(&messages, "ping") } },
        ),
    );
    try messages.waitFor(.response, 4);
    const refused = for (messages.events.items) |event| {
        if (event == .response and event.response.outcome == .err) break event.response.outcome.err.code;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(protocol.Response.Error.Code.no_model, refused);
}

test "a child whose reader cannot start is stopped before start fails" {
    // The child ignores TERM, and a process that it started keeps its error output open.
    const Limited = struct {
        var left: usize = 0;
        var vtable: Io.VTable = undefined;
        var inner: Io = undefined;
        var ready: []const u8 = "";
        var failed: Io.Timestamp = undefined;

        fn concurrent(
            userdata: ?*anyopaque,
            result_len: usize,
            result_alignment: std.mem.Alignment,
            context: []const u8,
            context_alignment: std.mem.Alignment,
            start: *const fn (*const anyopaque, *anyopaque) void,
        ) Io.ConcurrentError!*Io.AnyFuture {
            if (left == 0) {
                for (0..5000) |_| {
                    const pid = Io.Dir.cwd().readFileAlloc(inner, ready, testing.allocator, .limited(32)) catch "";
                    defer testing.allocator.free(pid);
                    if (std.mem.endsWith(u8, pid, "\n")) break;
                    // ziglint-ignore: Z026
                    Io.sleep(inner, .fromMilliseconds(1), .awake) catch {};
                }
                failed = Io.Clock.awake.now(inner);
                return error.ConcurrencyUnavailable;
            }
            left -= 1;
            return inner.vtable.concurrent(
                userdata,
                result_len,
                result_alignment,
                context,
                context_alignment,
                start,
            );
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const ready = try Io.Dir.path.join(
        testing.allocator,
        &.{ buffer[0..try tmp.dir.realPath(testing.io, &buffer)], "ready" },
    );
    defer testing.allocator.free(ready);
    Limited.inner = testing.io;
    Limited.vtable = testing.io.vtable.*;
    Limited.vtable.concurrent = Limited.concurrent;
    Limited.left = 1;
    Limited.ready = ready;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &Limited.vtable };
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var ending: Ending = .{ .io = testing.io };
    defer ending.deinit();

    try testing.expectError(
        error.ConcurrencyUnavailable,
        Child.start(
            testing.allocator,
            io,
            &.{ "/bin/sh", "-c", "trap '' TERM; sleep 10 & echo $! > \"$0\"; wait", ready },
            .inherit,
            null,
            messages.deliveries(),
            ending.sink(),
        ),
    );
    const took = Limited.failed.durationTo(Io.Clock.awake.now(testing.io)).toMilliseconds();
    const pid = try tmp.dir.readFileAlloc(testing.io, "ready", testing.allocator, .limited(32));
    defer testing.allocator.free(pid);
    // ziglint-ignore: Z026
    std.posix.kill(try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, pid, "\n"), 10), .KILL) catch {};
    try testing.expect(took < 2000);
}

test "a core compresses its session file when it ends and a new core goes on with it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const state = tmp.path();
    const environ = try tmp.env(arena);

    var id: []const u8 = "";
    for ([_][]const []const u8{
        &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake" },
        &.{ exe, "serve", "--stdio", "--no-init", "--continue" },
    }) |argv| {
        var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
        defer messages.deinit();
        var ending: Ending = .{ .io = io };
        defer ending.deinit();
        const child = try Child.start(
            testing.allocator,
            io,
            argv,
            .{ .dir = tmp.dir },
            &environ,
            messages.deliveries(),
            ending.sink(),
        );
        defer child.stop();

        const core = child.sink();
        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
        try messages.waitFor(.response, 1);
        const session = messages.events.items[0].response.outcome.result.attach.snapshot.session;
        try testing.expectEqual(Journal.id_len, session.id.len);
        // The second core has no model flag: the session names the model.
        try testing.expectEqualStrings("fake/fake", session.model);
        if (id.len > 0) {
            try testing.expectEqualStrings(id, session.id);
        }
        id = try arena.dupe(u8, session.id);
        try subscribeRoot(core, &messages);

        try testing.expect(
            core.send(
                .{ .id = 1, .method = .{ .prompt_send = try promptFor(&messages, "ping") } },
            ),
        );
        try messages.waitForRunEnds(1);
    }

    const dir = try session_dirs.openDir(io, try Io.Dir.path.join(arena, &.{ state, "jig", "sessions" }), state);
    defer dir.close(io);
    try testing.expectError(error.FileNotFound, dir.statFile(io, try arena.print("{s}.jsonl", .{id}), .{}));
    var journal: Journal = undefined;
    const loaded = try journal.open(testing.allocator, io, dir, id, null);
    defer loaded.deinit(testing.allocator);
    journal.close();
    try testing.expectEqual(4, loaded.history.len);
    const messages = loaded.history.items(.message);
    try testing.expectEqualStrings("ping", messages[2].user.text);
    try testing.expectEqualStrings("pong", messages[3].assistant.text);
}

test "the built jig restarts into a new core that goes on with the session and shows it again" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.start(&.{ "serve", "--stdio", "--no-init", "--model", "fake" });
    const core = tc.child.?.sink();
    try tc.attachAndRun("ping");
    const first = tc.messages.events.items[0].response.outcome.result.attach.snapshot.session;

    try testing.expect(core.send(.{ .id = 2, .method = .{ .restart = .{ .mode = .force } } }));
    try tc.messages.waitFor(.response, 5);
    tc.messages.collect();
    const before = tc.messages.events.items.len;
    try testing.expectEqualDeep(
        protocol.Response{ .id = 2, .outcome = .{ .result = .{ .restart = .restarting } } },
        tc.messages.events.items[before - 1].response,
    );

    try testing.expect(core.send(.{ .id = 3, .method = .{ .attach = .{ .version = protocol.version } } }));
    const root = try testing.allocator.dupe(u8, first.id);
    try testing.expect(core.send(.{ .id = 4, .method = .{ .subscribe = .{ .agent = root } } }));
    const rep = try testing.allocator.dupe(u8, first.id);
    try testing.expect(core.send(.{ .id = 5, .method = .{ .replay = .{ .agent = rep } } }));
    try tc.messages.waitFor(.replay_ended, 2);
    const after = tc.messages.events.items[before..];
    try testing.expectEqualStrings(first.id, after[0].response.outcome.result.attach.snapshot.session.id);
    try testing.expectEqualStrings("fake/fake", after[0].response.outcome.result.attach.snapshot.session.model);
    try testing.expectEqual(.response, std.meta.activeTag(after[1]));
    try testing.expectEqual(.response, std.meta.activeTag(after[2]));
    try testing.expectEqual(.replay_started, std.meta.activeTag(after[3]));
    try testing.expectEqualStrings("ping", after[4].user_message.text.?);
    try testing.expectEqualStrings("pong", after[5].reply.text);

    try testing.expect(core.send(.{ .id = 4, .method = .{ .prompt_send = try promptFor(&tc.messages, "ping") } }));
    try tc.messages.waitForRunEnds(2);
}

test "built jig reports unusable provider while working with another" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit(
        \\jig.providers["hosted"] = { url = "https://llm.example/${HOSTED_ACCOUNT}/v1", models = { big = {} } }
    );
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--model", "fake" });
    const core = tc.child.?.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try subscribeRoot(core, &tc.messages);
    try testing.expectEqualStrings(
        "fake/fake",
        tc.messages.events.items[0].response.outcome.result.attach.snapshot.session.model,
    );
    try testing.expectEqualStrings(
        "the provider hosted is not available: HOSTED_ACCOUNT is not set",
        tc.messages.events.items[2].notice.text(),
    );
    try testing.expect(core.send(.{ .id = 1, .method = .{ .prompt_send = try promptFor(&tc.messages, "ping") } }));
    try tc.messages.waitForRunEnds(1);
    try testing.expectEqualStrings("pong", try tc.messages.text(tc.arena()));
}

test "a core that restarts before the first prompt keeps the model that it started with" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const environ = try tmp.env(arena);
    const state = environ.get("XDG_STATE_HOME").?;
    const sessions_root = try Io.Dir.path.join(arena, &.{ state, "jig", "sessions" });

    for ([_][]const []const u8{
        &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake", "--thinking", "low" },
        &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake", "--no-session" },
    }, 0..) |argv, case| {
        var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
        defer messages.deinit();
        var ending: Ending = .{ .io = io };
        defer ending.deinit();
        const child = try Child.start(
            testing.allocator,
            io,
            argv,
            .{ .dir = tmp.dir },
            &environ,
            messages.deliveries(),
            ending.sink(),
        );
        defer child.stop();
        const core = child.sink();

        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
        // A core without a session file restarts only without its conversation.
        try testing.expect(core.send(.{ .id = 1, .method = .{ .restart = .{ .mode = .force } } }));
        try messages.waitFor(.response, 2);
        messages.collect();
        const before = messages.events.items.len;
        try testing.expectEqualDeep(
            protocol.Response{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } },
            messages.events.items[before - 1].response,
        );

        try testing.expect(core.send(.{ .id = 2, .method = .{ .attach = .{ .version = protocol.version } } }));
        try messages.waitFor(.response, 3);
        messages.collect();
        try testing.expectEqualStrings(
            "fake/fake",
            messages.events.items[before].response.outcome.result.attach.snapshot.session.model,
        );
        try subscribeRoot(core, &messages);
        if (case == 0) {
            const empty_list = try session_dirs.list(testing.allocator, io, sessions_root, state);
            defer session_dirs.freeSummaries(testing.allocator, empty_list);
            try testing.expectEqual(0, empty_list.len);
        }
        try testing.expect(
            core.send(
                .{ .id = 3, .method = .{ .prompt_send = try promptFor(&messages, "ping") } },
            ),
        );
        try messages.waitForRunEnds(1);
        if (case == 0) {
            const saved_list = try session_dirs.list(testing.allocator, io, sessions_root, state);
            defer session_dirs.freeSummaries(testing.allocator, saved_list);
            try testing.expectEqual(1, saved_list.len);
        }
    }
}

test "built jig runs init.lua defaults, notices and hooks" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.tmp.dir.createDirPath(testing.io, "jig");
    try tc.tmp.dir.writeFile(testing.io, .{
        .sub_path = "jig/words.lua",
        .data = "return { ended = 'the run ended' }",
    });
    try tc.writeInit(
        \\local words = require("words")
        \\jig.agents.default = { model = "fake" }
        \\jig.providers["local"] = { url = "http://127.0.0.1:9/v1", models = { small = {} } }
        \\jig.notify("loaded")
        \\jig.on("turn_end", function(ctx) jig.notify(words.ended); ctx.set("model", "local/small") end)
        \\jig.on("tool_call", function(_, call) return "no " .. call.name end)
        \\error("the rest is skipped")
    );
    try tc.start(&.{ "serve", "--stdio", "--no-session" });
    const core = tc.child.?.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try subscribeRoot(core, &tc.messages);
    try testing.expectEqualStrings(
        "fake/fake",
        tc.messages.events.items[0].response.outcome.result.attach.snapshot.session.model,
    );
    try testing.expectEqualStrings("init.lua:7: the rest is skipped", tc.messages.events.items[2].notice.text());
    try testing.expectEqualStrings("loaded", tc.messages.events.items[3].notice.text());
    try testing.expectEqual(.info, tc.messages.events.items[3].notice.kind);

    try testing.expect(core.send(.{ .id = 1, .method = .{ .prompt_send = try promptFor(&tc.messages, "tools") } }));
    try tc.messages.waitForRunEnds(1);
    tc.messages.collect();
    // The hook blocks every call, so the script of the fake model writes no file here.
    var blocked: usize = 0;
    var ended = false;
    for (tc.messages.events.items) |event| switch (event) {
        .tool_result => |result| {
            try testing.expect(result.is_error);
            blocked += 1;
        },
        .notice => |notice| ended = ended or std.mem.eql(u8, notice.text(), "the run ended"),
        else => {},
    };
    try testing.expect(blocked >= 1);
    try testing.expect(ended);

    // The hook selected a model, as a UI does.
    try tc.messages.waitFor(.selection, 1);
    tc.messages.collect();
    const selected = for (tc.messages.events.items) |event| switch (event) {
        .selection => |selection| break selection,
        else => {},
    } else unreachable;
    try testing.expectEqualStrings("local/small", selected.model);
}

test "built jig --no-init skips init.lua" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit("jig.notify('loaded')");
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" });
    try tc.attachAndRun("ping");
    try testing.expectEqual(0, tc.messages.count(.notice));
}

test "the built jig freezes Lua tool and hook registration after init" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit(
        \\local runs = 0
        \\jig.tool { name = "bash", advance = function() return "original " .. runs end }
        \\jig.on("step_start", function()
        \\  local added, hook_err = pcall(jig.on, "turn_end", function() end)
        \\  local replaced, tool_err = pcall(jig.tool, { name = "bash", advance = function() return "late replacement"
        \\    end })
        \\  assert(not added and hook_err:find("jig.on", 1, true))
        \\  assert(not replaced and tool_err:find("jig.tool", 1, true))
        \\  runs = runs + 1
        \\end)
    );
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--model", "fake" });
    try tc.attachAndRun("$ ignored");
    for (tc.messages.events.items) |event| {
        if (event == .tool_result) {
            try testing.expectEqualStrings("original 1", event.tool_result.body[0].bundle.plain().?);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "a command of the built jig does not inherit the handover variable" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.environ.put("JIG_HANDOVER", "1:9");
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" });
    try tc.attachAndRun("$ echo \"handover=[$JIG_HANDOVER]\"");
    for (tc.messages.events.items) |event| {
        if (event != .tool_result) continue;
        const text = event.tool_result.body[0].bundle.plain().?;
        return testing.expect(std.mem.find(u8, text, "handover=[]") != null);
    }
    return error.TestUnexpectedResult;
}

test "built jig runs the ui_attach hooks on the options of a UI" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.agents.default = { model = "fake" }
        \\jig.on("ui_attach", function(_, ui)
        \\  ui.options.footer = { { ui.options.footer[1][1] .. " changed" } }
        \\end)
    });
    const environ = try tmp.env(arena);

    for ([_]struct { []const []const u8, []const u8 }{
        .{
            &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
            "{\"footer\":[[\"default\"]]}",
        },
        .{ &.{ exe, "serve", "--stdio", "--no-session" }, "{\"footer\":[[\"default changed\"]]}" },
    }) |case| {
        var messages: Messages = .{ .io = io };
        defer messages.deinit();
        var ending: Ending = .{ .io = io };
        defer ending.deinit();
        const child = try Child.start(
            testing.allocator,
            io,
            case[0],
            .{ .dir = tmp.dir },
            &environ,
            messages.deliveries(),
            ending.sink(),
        );
        defer child.stop();
        const options = try testing.allocator.dupe(u8, "{\"footer\":[[\"default\"]]}");
        const method: Request.Method = .{ .attach = .{ .version = protocol.version, .options = .{ .text = options } } };
        const attach: Request = .{ .id = 0, .method = method };
        try testing.expect(child.sink().send(attach));
        try messages.waitFor(.response, 1);
        for (messages.events.items) |event| if (event == .response) {
            try testing.expectEqualStrings(case[1], event.response.outcome.result.attach.options.text);
        };
    }
}

test "built jig reloads UI options in place" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.environ.put("JIG_TEST_ENV", "ok");
    try tc.writeInit(
        \\assert(os.getenv("JIG_TEST_ENV") == "ok")
        \\jig.vars.set("phase", "v1")
        \\jig.vars.set("stale", "gone")
        \\jig.on("ui_attach", function(_, ui)
        \\  ui.options.phase = "v1 " .. table.concat(ui.accept, ",")
        \\end)
    );
    try tc.start(&.{ "serve", "--stdio", "--model", "fake" });
    const core = tc.child.?.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{
        .version = protocol.version,
        .name = try testing.allocator.dupe(u8, "tui"),
        .options = .{ .text = try testing.allocator.dupe(u8, "{\"phase\":\"default\"}") },
        .accept = try owned.dupe(testing.allocator, @as([]const []const u8, &.{ "text/html", "image/*" })),
    } } }));
    try subscribeRoot(core, &tc.messages);
    try testing.expectEqualStrings(
        "{\"phase\":\"v1 text/html,image/*\"}",
        tc.messages.events.items[0].response.outcome.result.attach.options.text,
    );

    try tc.writeInit(
        \\jig.vars.set("phase", "v2")
        \\jig.every(0.02, function() jig.vars.set("tick", 1) end)
        \\jig.on("ui_attach", function(_, ui)
        \\  local listed = jig.ui.list()[1].accept
        \\  ui.options.phase = "v2 " .. table.concat(ui.accept, ",") .. " " .. table.concat(listed, ",")
        \\end)
    );
    try testing.expect(core.send(.{ .id = 9, .method = .{ .restart = .{} } }));
    try tc.messages.waitFor(.ui_options, 1);
    tc.messages.collect();

    var saw_reloaded = false;
    var saw_options = false;
    var saw_removed_var = false;
    for (tc.messages.events.items) |msg| switch (msg) {
        .response => |resp| if (resp.id == 9) {
            try testing.expectEqualDeep(
                protocol.Response{ .id = 9, .outcome = .{ .result = .{ .restart = .reloaded } } },
                resp,
            );
            saw_reloaded = true;
        },
        .ui_options => |opts| {
            try testing.expectEqualStrings("{\"phase\":\"v2 text/html,image/* text/html,image/*\"}", opts.text);
            saw_options = true;
        },
        .vars => |vars| {
            if (std.mem.find(u8, vars.text, "\"stale\":null") != null) saw_removed_var = true;
        },
        else => {},
    };
    try testing.expect(saw_reloaded);
    try testing.expect(saw_options);
    try testing.expect(saw_removed_var);
}

test "a reload and a restart run the file of --lua again and report its errors" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const path = try Io.Dir.path.join(tc.arena(), &.{ tc.tmp.path(), "session.lua" });
    try tc.tmp.dir.writeFile(testing.io, .{ .sub_path = "session.lua", .data = "jig.vars.set('phase', 'v1')" });
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--no-init", "--model", "fake", "--lua", path });
    const core = tc.child.?.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try subscribeRoot(core, &tc.messages);

    try tc.tmp.dir.writeFile(testing.io, .{
        .sub_path = "session.lua",
        .data = "jig.vars.set('phase', 'v2')\nerror('late')",
    });
    const vars_count = tc.messages.count(.vars);
    const responses = tc.messages.count(.response);
    try testing.expect(core.send(.{ .id = 9, .method = .{ .restart = .{} } }));
    try tc.messages.waitFor(.vars, vars_count + 1);
    try tc.messages.waitFor(.response, responses + 1);
    tc.messages.collect();

    var reported = false;
    var changed = false;
    for (tc.messages.events.items) |msg| switch (msg) {
        .notice => |notice| if (std.mem.eql(u8, notice.text(), "session.lua:2: late")) {
            reported = true;
        },
        .vars => |vars| if (std.mem.find(u8, vars.text, "\"phase\":\"v2\"") != null) {
            changed = true;
        },
        else => {},
    };
    try testing.expect(reported);
    try testing.expect(changed);

    try tc.tmp.dir.writeFile(testing.io, .{
        .sub_path = "session.lua",
        .data = "jig.auth.other = { env = 'OTHER_KEY' }\nerror('later')",
    });
    var notices = tc.messages.count(.notice);
    try testing.expect(core.send(.{ .id = 10, .method = .{ .restart = .{} } }));
    try tc.messages.waitFor(.response, responses + 2);
    tc.messages.collect();
    const events = tc.messages.events.items;
    const restarted = for (events) |msg| {
        if (msg == .response and msg.response.id == 10) break msg.response;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualDeep(
        protocol.Response{ .id = 10, .outcome = .{ .result = .{ .restart = .restarting } } },
        restarted,
    );
    const seen = events.len;
    try testing.expect(core.send(.{ .id = 11, .method = .{ .attach = .{ .version = protocol.version } } }));
    try tc.messages.waitFor(.response, responses + 3);
    try subscribeRoot(core, &tc.messages);
    while (true) {
        notices += 1;
        try tc.messages.waitFor(.notice, notices);
        tc.messages.collect();
        for (tc.messages.events.items[seen..]) |msg| {
            if (msg == .notice and std.mem.eql(u8, msg.notice.text(), "session.lua:2: later")) return;
        }
    }
}

test "built jig reloads in place without disrupting a running background job" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit("jig.vars.set('tag', 'before')\n");
    try tc.start(&.{ "serve", "--stdio", "--model", "fake" });
    const core = tc.child.?.sink();

    try tc.attachAndRun("agent");
    try tc.messages.waitFor(.job_started, 1);

    try tc.writeInit("jig.vars.set('tag', 'after')\n");
    try testing.expect(core.send(.{ .id = 9, .method = .{ .restart = .{} } }));
    try tc.messages.waitFor(.response, 5);
    tc.messages.collect();
    var saw_reloaded = false;
    var saw_job_end = false;
    for (tc.messages.events.items) |msg| switch (msg) {
        .response => |resp| if (resp.id == 9) {
            try testing.expectEqualDeep(
                protocol.Response{ .id = 9, .outcome = .{ .result = .{ .restart = .reloaded } } },
                resp,
            );
            saw_reloaded = true;
        },
        .job_ended => saw_job_end = true,
        else => {},
    };
    try testing.expect(saw_reloaded);
    try testing.expect(!saw_job_end);
}

test "built jig falls back to exec restart when binary on disk is replaced" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    const dir = temp.tmp.dir;
    const built = try builtJig(io);
    defer testing.allocator.free(built);
    const exe = try temp.path("program");
    try Io.Dir.cwd().copyFile(built, dir, "program", io, .{});
    const environ = try temp.tmp.env(arena);

    var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        io,
        &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake" },
        .{ .dir = dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    const core = child.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 1);

    try dir.rename("program", dir, "old-program", io);
    try Io.Dir.cwd().copyFile(built, dir, "program", io, .{});

    try testing.expect(core.send(.{ .id = 1, .method = .{ .restart = .{} } }));
    try messages.waitFor(.response, 2);
    messages.collect();
    try testing.expectEqualDeep(
        protocol.Response{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } },
        messages.events.items[messages.events.items.len - 1].response,
    );
}

fn expectSigned(arena: Allocator, io: Io, path: []const u8) !void {
    const checked = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ "/usr/bin/codesign", "--verify", "--strict", path } },
    );
    errdefer std.debug.print("{s}", .{checked.stderr});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, checked.term);
}

test "the built jig pins the signed launcher without shims and replaces it on restart" {
    if (!sandbox.supported) return error.SkipZigTest;
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    const dir = temp.tmp.dir;
    const built = try builtJig(io);
    defer testing.allocator.free(built);
    const exe = try temp.path("program");
    try Io.Dir.cwd().copyFile(built, dir, "program", io, .{});
    _ = try temp.write("jig/init.lua", "jig.sandbox = {}\n");
    const environ = try temp.tmp.env(arena);
    const rt = environ.get("TMPDIR").?;
    const live = try arena.print("{s}/jig/ui-{d}", .{ rt, std.c.getpid() });
    try Io.Dir.cwd().createDirPath(io, live);
    try runtime.writePid(io, live, std.c.getpid());
    const sibling = try Io.Dir.path.join(arena, &.{ live, "live" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sibling, .data = "another live core" });

    var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        io,
        &.{ exe, "serve", "--stdio", "--model", "fake" },
        .{ .dir = dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    const core = child.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const sid = try arena.dupe(u8, try rootId(&messages));

    const root = try arena.print("{s}/jig/{s}", .{ rt, sid });
    const launcher = try Io.Dir.path.join(arena, &.{ root, sandbox.launcher_name });
    const socket = try Io.Dir.path.join(arena, &.{ root, runtime.socket_name });
    const marker = try Io.Dir.path.join(arena, &.{ root, "old-runtime" });
    const signed = try dir.statFile(io, launcher, .{});
    try testing.expect(signed.inode != (try dir.statFile(io, "program", .{})).inode);
    try dir.access(io, socket, .{});
    try testing.expectEqual(@as(?u32, @intCast(child.process.inner.child.id.?)), runtime.readPid(io, root));

    try dir.rename("program", dir, "old-program", io);
    try expectSigned(arena, io, launcher);
    try Io.Dir.cwd().copyFile(built, dir, "program", io, .{});
    try dir.writeFile(io, .{ .sub_path = marker, .data = "old runtime" });
    const old_launcher = try dir.openFile(io, launcher, .{});
    defer old_launcher.close(io);
    _ = try temp.write("jig/init.lua", "jig.sandbox = { commands = { jig_test_missing_command = {} } }\n");
    try testing.expect(core.send(.{ .id = 1, .method = .{ .restart = .{} } }));
    try messages.waitFor(.response, 2);
    try testing.expectEqualDeep(
        protocol.Response{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } },
        messages.events.items[messages.events.items.len - 1].response,
    );
    // The new core answers the attach once it is ready.
    try testing.expect(core.send(.{ .id = 2, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 3);
    const sid2 = try arena.dupe(
        u8,
        messages.events.items[messages.events.items.len - 1].response.outcome.result.attach.snapshot.session.id,
    );
    const root2 = try arena.print("{s}/jig/{s}", .{ rt, sid2 });
    const launcher2 = try Io.Dir.path.join(arena, &.{ root2, sandbox.launcher_name });
    try testing.expectError(error.FileNotFound, dir.access(io, marker, .{}));
    try testing.expect((try dir.statFile(io, launcher2, .{})).inode != signed.inode);
    try expectSigned(arena, io, launcher2);

    _ = try temp.write("jig/init.lua", "jig.sandbox = nil\n");
    try testing.expect(core.send(.{ .id = 3, .method = .{ .restart = .{} } }));
    try messages.waitFor(.response, 4);
    try testing.expectEqualDeep(
        protocol.Response{ .id = 3, .outcome = .{ .result = .{ .restart = .restarting } } },
        messages.events.items[messages.events.items.len - 1].response,
    );
    try testing.expect(core.send(.{ .id = 4, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 5);
    const sid3 = try arena.dupe(
        u8,
        messages.events.items[messages.events.items.len - 1].response.outcome.result.attach.snapshot.session.id,
    );
    const root3 = try arena.print("{s}/jig/{s}", .{ rt, sid3 });
    const launcher3 = try Io.Dir.path.join(arena, &.{ root3, sandbox.launcher_name });
    const socket3 = try Io.Dir.path.join(arena, &.{ root3, runtime.socket_name });
    try testing.expectError(error.FileNotFound, dir.access(io, launcher3, .{}));
    try dir.access(io, socket3, .{});
    try testing.expectEqual(@as(?u32, @intCast(child.process.inner.child.id.?)), runtime.readPid(io, root3));
    try dir.access(io, sibling, .{});
}

test "the built jig refuses to start a sandbox without a pinned launcher" {
    if (!sandbox.supported) return error.SkipZigTest;
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    const dir = temp.tmp.dir;
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);
    _ = try temp.write("jig/init.lua", "jig.sandbox = {}\n");
    const blocked = "rt/jig";
    _ = try temp.write(blocked, "cannot create the runtime directory here");
    const environ = try temp.tmp.env(arena);
    const result = try std.process.run(arena, io, .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--model", "fake" },
        .cwd = .{ .dir = dir },
        .environ_map = &environ,
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try testing.expect(std.mem.find(u8, result.stderr, "cannot pin the sandbox launcher") != null);
}

test "built jig applies per-command shim rules, denies with reason and falls back to base" {
    if (!sandbox.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.createDirPath(io, "work/guarded");
    const work = try Io.Dir.path.join(arena, &.{ tmp.path(), "work" });
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data = try arena.print(
        \\jig.agents.default = {{ model = "fake" }}
        \\jig.sandbox = {{
        \\  write = {{ allow = {{ "{0s}" }}, deny = {{ "{0s}/guarded" }} }},
        \\  commands = {{
        \\    touch = {{ write = {{ allow = {{ "{0s}/guarded" }} }} }},
        \\    mkdir = {{ "deny", {{ reason = "use the write tool" }} }},
        \\  }},
        \\}}
    , .{work}) });
    const environ = try tmp.env(arena);

    var messages: Messages = .{ .io = io, .skip = protocol_testing.isState };
    defer messages.deinit();
    var ending: Ending = .{ .io = io };
    defer ending.deinit();
    const child = try Child.start(
        testing.allocator,
        io,
        &.{ exe, "serve", "--stdio", "--no-session" },
        .{ .dir = tmp.dir },
        &environ,
        messages.deliveries(),
        ending.sink(),
    );
    defer child.stop();
    const core = child.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    const touch_path = (try shims.find(arena, io, environ.get("PATH") orelse "", "touch", null)).?;
    const mkdir_path = (try shims.find(arena, io, environ.get("PATH") orelse "", "mkdir", null)).?;
    const script = try arena.print(
        \\$ touch {0s}/guarded/a; echo touch=$?;
        \\ mkdir {0s}/new; echo mkdir=$?;
        \\ {1s} {0s}/direct_touch; echo direct_touch=$?;
        \\ {2s} {0s}/direct_mkdir; echo direct_mkdir=$?;
        \\ printf x | tee {0s}/guarded/b > /dev/null; echo tee=$?;
        \\ echo '{{"id":1,"method":"interrupt","params":""}}' |
        \\ nc -U "$(dirname "$(dirname "$(command -v touch)")")/sock";
        \\ echo nc=$?
    , .{ work, touch_path, mkdir_path });
    try subscribeRoot(core, &messages);
    try testing.expect(
        core.send(
            .{ .id = 1, .method = .{ .prompt_send = try promptFor(&messages, script) } },
        ),
    );
    try messages.waitForRunEnds(1);
    messages.collect();

    const output = for (messages.events.items) |event| switch (event) {
        .tool_result => |result| break result.body[0].bundle.plain().?,
        else => {},
    } else return error.TestUnexpectedResult;
    errdefer std.debug.print("the command printed:\n{s}\n", .{output});
    try testing.expect(std.mem.find(u8, output, "touch=0") != null);
    try tmp.dir.access(io, "work/guarded/a", .{});
    try testing.expect(std.mem.find(u8, output, "jig: use the write tool") != null);
    try testing.expect(std.mem.find(u8, output, "mkdir=1") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/new", .{}));
    try testing.expect(std.mem.find(u8, output, "direct_touch=0") == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/direct_touch", .{}));
    try testing.expect(std.mem.find(u8, output, "direct_mkdir=0") == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/direct_mkdir", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/guarded/b", .{}));
    try testing.expect(std.mem.find(u8, output, "tee=1") != null);
    // The socket of the core is next to the shims, and no sandboxed process reaches it.
    try testing.expect(std.mem.find(u8, output, "nc=0") == null);
    try testing.expect(std.mem.find(u8, output, "nc=1") != null);
    const sid = try arena.dupe(u8, try rootId(&messages));
    const runtime_dir = try arena.print("{s}/jig/{s}", .{ environ.get("TMPDIR").?, sid });
    try expectSigned(arena, io, try Io.Dir.path.join(arena, &.{ runtime_dir, sandbox.launcher_name }));
    try expectSigned(arena, io, try Io.Dir.path.join(arena, &.{ runtime_dir, "bin/touch" }));
}

test "the built jig holds the tools to the sandbox policy of init.lua and tells the model about it" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit(
        \\jig.agents.default = { model = "fake" }
        \\jig.sandbox = { write = { deny = { ".", "" } } }
        \\jig.on("step_start", function(_, event)
        \\  if event.prompt.jig.sandbox[1]:find("- Writes are not allowed below: ", 1, true) then
        \\    jig.notify("the prompt has the policy") end
        \\end)
    );
    try tc.start(&.{ "serve", "--stdio", "--no-session" });
    try tc.attachAndRun("tools");
    tc.messages.collect();

    var refused: usize = 0;
    var told = false;
    var problem = false;
    for (tc.messages.events.items) |event| switch (event) {
        .tool_result => |result| if (result.body.len > 0 and std.mem.endsWith(
            u8,
            result.body[0].bundle.plain() orelse "",
            ": the sandbox does not allow a write here",
        )) {
            try testing.expect(result.is_error);
            refused += 1;
        },
        .notice => |notice| {
            told = told or std.mem.eql(u8, notice.text(), "the prompt has the policy");
            problem = problem or std.mem.eql(u8, notice.text(), "the sandbox pattern  is not used: it is empty");
        },
        else => {},
    };
    // The two writes of the script.
    try testing.expectEqual(2, refused);
    try testing.expect(told);
    try testing.expect(problem);
    try testing.expectError(error.FileNotFound, tc.tmp.dir.statFile(testing.io, "fake.txt", .{}));
}

test "jig named jig-sandbox runs a program in the sandbox of the profile on the descriptor it names" {
    if (!sandbox.supported) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const blocked = try Io.Dir.path.join(arena, &.{ tmp.path(), "blocked" });
    const jig = try Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const profile = "(version 1)(allow default)(deny file-write*)(allow file-write* (literal \"/dev/null\"))";

    const script = try arena.print(
        "exec 3>&- ; printf '%s' '{s}' > profile; exec 3<profile; exec -a jig-sandbox {s} 3 /bin/sh -c 'touch {s} " ++
            "2>&1; echo \"fd3: $(ls /dev/fd/3 2>&1 | head -c 2)\"'",
        .{ profile, jig, blocked },
    );
    const environ = try tmp.env(arena);
    const sandboxed = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ "/bin/bash", "-c", script }, .cwd = .{ .dir = tmp.dir }, .environ_map = &environ },
    );
    errdefer std.debug.print("{s}{s}\n", .{ sandboxed.stdout, sandboxed.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sandboxed.term);
    try testing.expect(std.mem.find(u8, sandboxed.stdout, "Operation not permitted") != null);
    // The program does not get the profile's descriptor.
    try testing.expect(std.mem.find(u8, sandboxed.stdout, "fd3: ls") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "blocked", .{}));

    const bad = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/bash", "-c", try arena.print("exec -a jig-sandbox {s} 3 /bin/true 3</dev/null", .{jig}) },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 126 }, bad.term);
    try testing.expectStringStartsWith(bad.stderr, "jig: cannot apply the sandbox");
}

test "zig build installs the Lua type definitions below the prefix of jig" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try builtJig(io);
    defer testing.allocator.free(exe);
    const prefix = Io.Dir.path.dirname(Io.Dir.path.dirname(exe).?).?;
    const path = try Io.Dir.path.join(arena, &.{ prefix, "share", "jig", "types", "jig.lua" });
    const installed = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    try testing.expectEqualStrings(extension.types, installed);
}

test "built jig leaves sandbox off by default and includes jig.prompt sections" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    try tc.writeInit(
        \\jig.agents.default = { model = "fake" }
        \\jig.prompt.project = "Rules of the project."
        \\jig.on("step_start", function(_, event)
        \\  jig.notify(event.prompt.jig.sandbox and "sandbox" or "none")
        \\  local prompt = event.prompt
        \\  if not prompt.jig[1]:find("You are a coding assistant", 1, true) then jig.notify("missing: base") end
        \\  if not prompt.jig.directory[1]:find("Working directory: ", 1, true) then jig.notify("missing: directory")
        \\    end
        \\  if prompt.project[1] ~= "Rules of the project." then jig.notify("missing: project") end
        \\end)
    );
    try tc.start(&.{ "serve", "--stdio", "--no-session" });
    try tc.attachAndRun("ping");
    tc.messages.collect();

    var told: ?[]const u8 = null;
    for (tc.messages.events.items) |event| switch (event) {
        .notice => |notice| {
            if (std.mem.eql(u8, notice.text(), "sandbox") or std.mem.eql(u8, notice.text(), "none")) {
                told = notice.text();
            }
            try testing.expect(!std.mem.startsWith(u8, notice.text(), "missing"));
            try testing.expect(std.mem.find(u8, notice.text(), "no sandbox for commands") == null);
        },
        else => {},
    };
    try testing.expectEqualStrings("none", told.?);
}

test "built jig exposes installed docs in prompt and jig.paths.docs" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const arena = tc.arena();
    const io = testing.io;
    const prefix = Io.Dir.path.dirname(Io.Dir.path.dirname(tc.exe).?).?;
    const docs = try Io.Dir.path.join(arena, &.{ prefix, "share", "jig", "doc" });
    const root = try Io.Dir.cwd().realPathFileAlloc(io, docs, arena);

    try tc.writeInit(try arena.print(
        \\jig.agents.default = {{ model = "fake" }}
        \\jig.on("step_start", function(_, event)
        \\  local section = jig.paths.docs .. ": start with index.md"
        \\  local has_docs = jig.paths.docs == "{s}" and event.prompt.jig.docs[1]:find(section, 1, true) ~= nil
        \\  local web_example = jig.fs.path.join(jig.paths.docs, "examples", "web", "init.lua")
        \\  local has_web = jig.fs.stat(web_example) ~= nil
        \\  local has_sock = jig.paths.socket ~= nil and jig.paths.socket:sub(-5) == "/sock"
        \\  jig.notify((has_docs and has_web and has_sock) and "docs" or "no docs")
        \\end)
    , .{root}));
    try tc.start(&.{ "serve", "--stdio", "--no-session" });
    try tc.attachAndRun("ping");
    tc.messages.collect();
    var told: ?[]const u8 = null;
    for (tc.messages.events.items) |event| switch (event) {
        .notice => |notice| if (std.mem.endsWith(u8, notice.text(), "docs")) {
            told = notice.text();
        },
        else => {},
    };
    try testing.expectEqualStrings("docs", told.?);
}

test "built jig includes context files and skills in prompt and warns on duplicate skill" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const arena = tc.arena();
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "config/jig/AGENTS.md", "GLOBAL RULES" },
        .{ "config/jig/NOTES.md", "GLOBAL NOTES" },
        .{ "config/jig/skills/demo/SKILL.md", "---\nname: demo\ndescription: The config one.\n---\n" },
        .{ "data/jig/skills/demo/SKILL.md", "---\nname: demo\ndescription: The data one.\n---\n" },
        .{
            "config/jig/init.lua",
            \\jig.agents.default = { model = "fake" }
            \\table.insert(jig.resources.context, "NOTES.md")
            \\jig.on("step_start", function(_, event)
            \\  local text = event.prompt.jig.context[1] .. event.prompt.jig.skills[1]
            \\  for _, part in ipairs({ "GLOBAL RULES", "GLOBAL NOTES", "- demo:", "The data one." }) do
            \\    if not text:find(part, 1, true) then jig.notify("missing: " .. part) end
            \\  end
            \\  if text:find("The config one.", 1, true) then jig.notify("both skills") end
            \\end)
        },
    };
    for (files) |file| {
        try tc.tmp.dir.createDirPath(io, Io.Dir.path.dirname(file[0]).?);
        try tc.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    const root = tc.tmp.path();
    try tc.environ.put("XDG_CONFIG_HOME", try Io.Dir.path.join(arena, &.{ root, "config" }));
    try tc.environ.put("XDG_DATA_HOME", try Io.Dir.path.join(arena, &.{ root, "data" }));

    try tc.start(&.{ "serve", "--stdio", "--no-session" });
    try tc.attachAndRun("ping");
    tc.messages.collect();

    var duplicate = false;
    for (tc.messages.events.items) |event| switch (event) {
        .notice => |notice| {
            errdefer std.debug.print("{s}\n", .{notice.text()});
            try testing.expect(!std.mem.startsWith(u8, notice.text(), "missing: "));
            try testing.expect(!std.mem.eql(u8, notice.text(), "both skills"));
            if (std.mem.startsWith(u8, notice.text(), "the skill demo is in more than one place; using ")) {
                duplicate = true;
                try testing.expect(std.mem.find(u8, notice.text(), "/data/jig/skills/demo/SKILL.md, not ") != null);
            }
        },
        else => {},
    };
    try testing.expect(duplicate);
}

test "built jig with --log-dir writes structured HTTP and retry logs" {
    var tc: TestCore = undefined;
    try tc.init(testing.io);
    defer tc.deinit();
    const arena = tc.arena();
    const io = testing.io;

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            const sse_body =
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n" ++
                "data: [DONE]\n\n";
            for (0..2) |attempt| {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [2048]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var content_len: usize = 0;
                while (true) {
                    const line = try sr.interface.takeDelimiterInclusive('\n');
                    const trimmed = std.mem.trimEnd(u8, line, "\r\n");
                    if (trimmed.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                        const raw = std.mem.trim(u8, trimmed["content-length:".len..], " \t");
                        content_len = std.fmt.parseInt(usize, raw, 10) catch 0;
                    }
                }
                try sr.interface.discardAll(content_len);
                var w_buf: [1024]u8 = undefined;
                var sw = conn.writer(io_arg, &w_buf);
                if (attempt == 0) {
                    try sw.interface.writeAll(
                        "HTTP/1.1 503 Service Unavailable\r\n" ++
                            "Retry-After: 0\r\n" ++
                            "Connection: close\r\n" ++
                            "Content-Length: 4\r\n\r\nbusy",
                    );
                } else {
                    try sw.interface.print(
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: text/event-stream\r\n" ++
                            "Connection: close\r\n" ++
                            "Content-Length: {d}\r\n\r\n{s}",
                        .{ sse_body.len, sse_body },
                    );
                }
                try sw.interface.flush();
            }
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    try tc.writeInit(try arena.print(
        \\jig.providers["demo"] = {{
        \\  url = "http://127.0.0.1:{d}/v1/chat/completions",
        \\  shape = "chat_completions",
        \\  models = {{ fast = {{}} }},
        \\}}
        \\jig.agents.default = {{ model = "demo/fast" }}
    , .{port}));
    try tc.start(&.{ "serve", "--stdio", "--no-session", "--log-dir", "." });
    try tc.attachAndRun("ping");
    try testing.expectEqualStrings("ok", try tc.messages.text(arena));
    try task.await(io);

    const session = tc.messages.events.items[0].response.outcome.result.attach.snapshot.session;
    const log_name = try arena.print("{s}.log", .{session.id});
    const logged = try tc.tmp.dir.readFileAlloc(io, log_name, arena, .limited(16 * 1024));
    try testing.expect(std.mem.find(u8, logged, "Z warn http: request_http_error model=fast status=503") != null);
    try testing.expect(std.mem.find(u8, logged, "Z warn session: retry model=demo/fast attempt=1/") != null);
    try testing.expect(std.mem.find(u8, logged, "Z info http: request_done model=fast status=200") != null);

    const persistent_path = try logging.defaultPath(arena, &tc.environ);
    const persistent = try Io.Dir.cwd().readFileAlloc(io, persistent_path, arena, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, persistent, "] http: request_http_error model=fast status=503") != null);
    try testing.expect(std.mem.find(u8, persistent, "] http: request_done model=fast status=200") != null);
}

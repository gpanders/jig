//! The two ends of the connection between a core and a client in two processes.
//! Each end reads `wire` lines from one byte stream and writes them to
//! another.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const Connection = @import("../core/connection.zig").Connection;
const Hangup = @import("../core/connection.zig").Hangup;
const Core = @import("../core/core.zig").Core;
const protocol = @import("../protocol/protocol.zig");
const Message = protocol.Message;
const Request = protocol.Request;
const protocol_testing = @import("../protocol/testing.zig");
const wire = @import("../protocol/wire.zig");
const models = @import("../providers/models.zig");
const provider_testing = @import("../providers/testing.zig");
const runtime = @import("../runtime/runtime.zig");
const helpers = @import("../testing.zig");

pub const ReadError = error{
    ReadFailed,
    OutOfMemory,
    /// The other end sent a line that is not a message.
    Untrusted,
};

pub const ServeError = ReadError || Io.Cancelable || error{
    /// The core refused a request, so the client would wait for its response.
    Refused,
};

/// The end in the process of the core. Do not move it after `sink`.
pub const CoreEnd = struct {
    gpa: Allocator,
    io: Io,
    /// Gets each message for the client as one line.
    out: Locked(*Io.Writer),
    /// Gets one line of text for each problem.
    log: *Io.Writer,
    /// The longest line that `serve` reads. It skips longer lines.
    max_line: usize = wire.max_line_bytes,
    /// A line that `serve` takes before it reads its input.
    unread: []const u8 = "",
    /// A request that waited for room in the core when `serve` was canceled.
    /// The next `serve` sends it first.
    held: ?Request = null,
    state: Locked(State) = .init(.{ .direct = .open }),

    pub const State = union(enum) {
        /// No `serveUntilHangup` loop supervises this end.
        direct: RequestWait,
        /// `serveUntilHangup` supervises this end and is not paused.
        supervised: Supervised,
        /// `pauseReading` requested the reader to stop before exec.
        pausing: struct { reader_running: bool },
        /// `serveUntilHangup` canceled the reader and is parked until `readOn` or `hangup`.
        paused,
        /// An accepted `stop` completed; reading ends cleanly.
        stopped,
        /// `hangup` ended the connection; terminal.
        hung,

        const RequestWait = union(enum) {
            open,
            settling: protocol.RequestId,
        };

        const Supervised = struct {
            reader_running: bool = false,
            wait: RequestWait = .open,
        };

        fn waitSlot(self: *State) ?*RequestWait {
            return switch (self.*) {
                .direct => |*w| w,
                .supervised => |*s| &s.wait,
                .pausing, .paused, .stopped, .hung => null,
            };
        }

        fn isSettling(self: *const State, id: protocol.RequestId) bool {
            return switch (self.*) {
                .direct => |w| w == .settling and w.settling == id,
                .supervised => |s| s.wait == .settling and s.wait.settling == id,
                .pausing, .paused, .stopped, .hung => false,
            };
        }

        fn clearSettling(self: *State, id: protocol.RequestId) bool {
            const slot = self.waitSlot() orelse return false;
            if (slot.* != .settling or slot.settling != id) return false;
            slot.* = .open;
            return true;
        }
    };

    pub fn deinit(self: *CoreEnd) void {
        if (self.held) |request| request.deinit(self.gpa);
        self.* = undefined;
    }

    /// Where the core sends its messages. A message is on its way to the client
    /// when `send` returns.
    pub fn sink(self: *CoreEnd) protocol.Sink(protocol.Delivery, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, delivery: protocol.Delivery) bool {
        const self: *CoreEnd = @ptrCast(@alignCast(ctx));
        const message = delivery.message;
        const written = if (self.out.lockCancelable(self.io)) |guard| locked: {
            defer guard.unlock(self.io);
            break :locked write(guard.value.*, delivery);
        } else |_| false;
        if (!written) {
            self.onWriteFailed();
        } else if (message == .response) {
            self.onResponse(message.response.id, message.response.outcome);
        }
        if (written) message.deinit(self.gpa);
        return written;
    }

    fn onResponse(self: *CoreEnd, id: protocol.RequestId, outcome: protocol.Response.Outcome) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (!guard.value.isSettling(id)) return;
        switch (outcome) {
            .err => {
                _ = guard.value.clearSettling(id);
                guard.broadcast(self.io);
            },
            .result => |result| switch (result) {
                .stop => {
                    guard.value.* = .stopped;
                    guard.broadcast(self.io);
                },
                .restart => |r| if (r != .restarting) {
                    _ = guard.value.clearSettling(id);
                    guard.broadcast(self.io);
                },
                else => {},
            },
        }
    }

    fn onWriteFailed(self: *CoreEnd) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const slot = guard.value.waitSlot() orelse return;
        if (slot.* == .settling) {
            slot.* = .open;
            guard.broadcast(self.io);
        }
    }

    fn write(out: *Io.Writer, delivery: protocol.Delivery) bool {
        wire.writeDelivery(out, delivery) catch return false;
        out.flush() catch return false;
        return true;
    }

    /// Lets `serve` read again after a `restart` that did not happen or was
    /// latched for later.
    pub fn readOn(self: *CoreEnd) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        switch (guard.value.*) {
            .direct => |*w| if (w.* == .settling) {
                w.* = .open;
                guard.broadcast(self.io);
            },
            .supervised => |*s| if (s.wait == .settling) {
                s.wait = .open;
                guard.broadcast(self.io);
            },
            .pausing => |p| {
                guard.value.* = .{ .supervised = .{ .reader_running = p.reader_running } };
                guard.broadcast(self.io);
            },
            .paused => {
                guard.value.* = .{ .supervised = .{} };
                guard.broadcast(self.io);
            },
            .stopped, .hung => {},
        }
    }

    /// Stops `serveUntilHangup` from reading input before a latched restart
    /// execs so bytes written by the re-attaching UI stay buffered for the new
    /// core. Call `readOn` if exec fails.
    pub fn pauseReading(self: *CoreEnd) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        switch (guard.value.*) {
            .supervised => |s| {
                if (s.wait == .settling) return;
                guard.value.* = .{ .pausing = .{ .reader_running = s.reader_running } };
                guard.broadcast(self.io);
            },
            .pausing => {},
            .direct, .paused, .stopped, .hung => return,
        }
        while (guard.value.* == .pausing) {
            guard.waitUncancelable(self.io);
        }
    }

    /// Forwards requests from `in` to `core` until EOF, using `sink()` as the
    /// sender. Malformed lines emit an error without stopping. Reads no further
    /// line until `core` has room for the last request. If `core` stopped,
    /// reports the request and returns `error.Refused`.
    ///
    /// Pauses reading after `restart` until refused or resumed via `readOn` so
    /// a replacement core reads subsequent client input. A `restart` with buffered
    /// trailing input returns `busy`. Stops after an accepted `stop`.
    pub fn serve(
        self: *CoreEnd,
        in: *Io.Reader,
        core: protocol.Sink(Request, .blocking),
    ) ServeError!void {
        if (self.held) |request| {
            self.held = null;
            if (try self.submit(request, "", in, core)) return;
        }
        const unread = self.unread;
        self.unread = "";
        if (unread.len > 0 and try self.take(unread, in, core)) return;
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (true) {
            const text = wire.readLine(in, &line, self.max_line) catch |err| switch (err) {
                error.LineTooLong => {
                    _ = in.discardDelimiterInclusive('\n') catch |failure| switch (failure) {
                        error.ReadFailed => return error.ReadFailed,
                        error.EndOfStream => return,
                    };
                    self.report("a line is too long", "");
                    if (try wire.rejection(self.gpa, line.written())) |response| {
                        _ = self.sink().send(.{ .message = .{ .response = response } });
                    }
                    continue;
                },
                else => |failure| return failure,
            } orelse return;
            if (try self.take(text, in, core)) return;
        }
    }

    /// Passes the request on the line `text` to `core`. Returns true once
    /// reading must stop (for example after an accepted `stop` or pause).
    fn take(
        self: *CoreEnd,
        text: []const u8,
        in: *Io.Reader,
        core: protocol.Sink(Request, .blocking),
    ) ServeError!bool {
        if (text.len == 0) {
            return false;
        }
        const request = wire.readRequest(self.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                self.report("not a request", text);
                if (try wire.rejection(self.gpa, text)) |response| {
                    _ = self.sink().send(.{ .message = .{ .response = response } });
                }
                return false;
            },
        };
        return self.submit(request, text, in, core);
    }

    /// Sends `request`, which the line `text` holds, to `core`. Returns true
    /// once reading must stop.
    fn submit(
        self: *CoreEnd,
        request: Request,
        text: []const u8,
        in: *Io.Reader,
        core: protocol.Sink(Request, .blocking),
    ) ServeError!bool {
        const is_restart = request.method == .restart and request.method.restart.mode != .cancel;
        const settles = is_restart or request.method == .stop;
        if (is_restart and in.bufferedLen() > 0) {
            request.deinit(self.gpa);
            const busy: protocol.Response = .{ .id = request.id, .outcome = .{ .err = .{ .code = .busy } } };
            _ = self.sink().send(.{ .message = .{ .response = busy } });
            return false;
        }
        if (settles) {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const slot = guard.value.waitSlot() orelse {
                request.deinit(self.gpa);
                return true;
            };
            std.debug.assert(slot.* == .open);
            slot.* = .{ .settling = request.id };
        }
        if (!core.send(request)) {
            if (settles) {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                if (guard.value.clearSettling(request.id)) guard.broadcast(self.io);
            }
            self.io.checkCancel() catch |err| {
                std.debug.assert(self.held == null);
                self.held = request;
                return err;
            };
            request.deinit(self.gpa);
            self.report("the core refused the request", text);
            return error.Refused;
        }
        if (settles) {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            while (guard.value.isSettling(request.id)) {
                guard.wait(self.io) catch |err| {
                    if (guard.value.clearSettling(request.id)) guard.broadcast(self.io);
                    return err;
                };
            }
            return switch (guard.value.*) {
                .stopped, .hung, .pausing, .paused => true,
                .direct, .supervised => false,
            };
        }
        return false;
    }

    /// Ends `serveUntilHangup` from a task that must not wait.
    pub fn hangup(self: *CoreEnd) Hangup {
        return .{ .ctx = self, .run = hangUp };
    }

    fn hangUp(ctx: *anyopaque) void {
        const self: *CoreEnd = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.* = .hung;
        guard.broadcast(self.io);
    }

    /// Like `serve`, but also returns once `hangup` runs, even while `in`
    /// stays open.
    pub fn serveUntilHangup(
        self: *CoreEnd,
        in: *Io.Reader,
        core: protocol.Sink(Request, .blocking),
    ) (ServeError || error{ConcurrencyUnavailable})!void {
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            switch (guard.value.*) {
                .hung, .stopped => return,
                .direct => |wait| guard.value.* = .{ .supervised = .{ .wait = wait } },
                .supervised, .pausing, .paused => unreachable,
            }
        }
        defer {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            switch (guard.value.*) {
                .hung, .stopped => {},
                .supervised => |s| {
                    std.debug.assert(!s.reader_running);
                    guard.value.* = .{ .direct = s.wait };
                },
                .pausing => |p| {
                    std.debug.assert(!p.reader_running);
                    guard.value.* = .{ .direct = .open };
                },
                .paused => guard.value.* = .{ .direct = .open },
                .direct => unreachable,
            }
            guard.broadcast(self.io);
        }

        const WaitOutcome = enum { reader_exited, pause, hung, stopped };

        while (true) {
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                while (true) switch (guard.value.*) {
                    .hung, .stopped => return,
                    .pausing => |p| {
                        std.debug.assert(!p.reader_running);
                        guard.value.* = .paused;
                        guard.broadcast(self.io);
                    },
                    .paused => try guard.wait(self.io),
                    .supervised => |*s| {
                        std.debug.assert(!s.reader_running);
                        s.reader_running = true;
                        break;
                    },
                    .direct => unreachable,
                };
            }

            var serving = self.io.concurrent(serveThenEnd, .{ self, in, core }) catch |err| {
                self.readerStopped();
                return err;
            };
            const waited: Io.Cancelable!WaitOutcome = wait: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                while (true) switch (guard.value.*) {
                    .supervised => |s| {
                        if (!s.reader_running) break :wait .reader_exited;
                        guard.wait(self.io) catch |err| break :wait err;
                    },
                    .pausing => break :wait .pause,
                    .hung => break :wait .hung,
                    .stopped => break :wait .stopped,
                    .direct, .paused => unreachable,
                };
            };
            const served = serving.cancel(self.io);
            const outcome = try waited;

            switch (outcome) {
                .hung, .stopped => return,
                .pause => {
                    const guard = self.state.lock(self.io);
                    defer guard.unlock(self.io);
                    switch (guard.value.*) {
                        .hung, .stopped => return,
                        .pausing => |p| {
                            std.debug.assert(!p.reader_running);
                            guard.value.* = .paused;
                            guard.broadcast(self.io);
                        },
                        .supervised => |s| std.debug.assert(!s.reader_running),
                        .paused, .direct => unreachable,
                    }
                },
                .reader_exited => return served,
            }
        }
    }

    fn readerStopped(self: *CoreEnd) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        switch (guard.value.*) {
            .supervised => |*s| s.reader_running = false,
            .pausing => |*p| p.reader_running = false,
            .stopped, .hung => {},
            .direct, .paused => unreachable,
        }
        guard.broadcast(self.io);
    }

    fn serveThenEnd(self: *CoreEnd, in: *Io.Reader, core: protocol.Sink(Request, .blocking)) ServeError!void {
        defer self.readerStopped();
        return self.serve(in, core);
    }

    fn report(self: *CoreEnd, problem: []const u8, line: []const u8) void {
        const shown = line[0..@min(line.len, 200)];
        const separator = if (shown.len == 0) "" else ": ";
        self.log.print("jig: {s}{s}{s}\n", .{ problem, separator, shown }) catch return;
        // ziglint-ignore: Z026
        self.log.flush() catch {};
    }
};

/// Serves the UIs that connect to the core's socket.
pub const SocketUi = struct {
    core: *Core,

    pub fn ui(self: *SocketUi) runtime.Ui {
        return .{ .ctx = self, .serve = serve };
    }

    fn serve(
        ctx: *anyopaque,
        first: []const u8,
        stream: Io.net.Stream,
        reader: *Io.net.Stream.Reader,
    ) Io.Cancelable!void {
        const self: *SocketUi = @ptrCast(@alignCast(ctx));
        const core = self.core;
        var out_buffer: [4096]u8 = undefined;
        var out = stream.writer(core.io, &out_buffer);
        var log_buffer: [256]u8 = undefined;
        var log = Io.File.stderr().writerStreaming(core.io, &log_buffer);
        var end: CoreEnd = .{
            .gpa = core.gpa,
            .io = core.io,
            .out = .init(&out.interface),
            .log = &log.interface,
            .unread = first,
        };
        defer end.deinit();
        const link = core.connect(end.sink(), end.hangup()) catch return;
        defer link.close();
        end.serveUntilHangup(&reader.interface, link.requests()) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            // ziglint-ignore: Z026
            log.interface.print("socket client error: {s}\n", .{@errorName(err)}) catch {};
            // ziglint-ignore: Z026
            log.interface.flush() catch {};
        };
    }
};

/// The end in the process of the client. Do not move it after `sink`.
pub const ClientEnd = struct {
    gpa: Allocator,
    io: Io,
    /// Gets each request for the core as one line.
    out: *Io.Writer,
    state: Locked(State) = .init(.{}),
    /// Maximum inbound line length in bytes. Longer lines stop `pump` with `Untrusted`.
    line_bytes_max: usize = wire.max_line_bytes,

    const State = struct {
        /// The method of each request that waits for its response. A restart
        /// result clears it, because the core that would answer the rest is gone.
        waiting: std.AutoHashMapUnmanaged(protocol.RequestId, std.meta.Tag(Request.Method)) = .empty,
        /// `pump` stopped, so no response can come any more.
        closed: bool = false,
    };

    pub fn deinit(self: *ClientEnd) void {
        self.state.inner.waiting.deinit(self.gpa);
        self.* = undefined;
    }

    /// Request sink for the client. Once `send` returns true, the request is in
    /// flight and receives exactly one response. Rejects requests after `pump`
    /// exits. Call from one task at a time.
    pub fn sink(self: *ClientEnd) protocol.Sink(Request, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: Request) bool {
        const self: *ClientEnd = @ptrCast(@alignCast(ctx));
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.closed) return false;
            guard.value.waiting.put(self.gpa, request.id, request.method) catch return false;
        }
        written: {
            wire.writeRequest(self.out, request) catch break :written;
            self.out.flush() catch break :written;
            request.deinit(self.gpa);
            return true;
        }
        _ = methodOf(self, request.id);
        return false;
    }

    pub fn pump(self: *ClientEnd, in: *Io.Reader, client: protocol.Sink(protocol.Delivery, .blocking)) ReadError!void {
        defer {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.closed = true;
        }
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (wire.readLine(in, &line, self.line_bytes_max) catch |err| return switch (err) {
            error.LineTooLong => error.Untrusted,
            else => |failure| failure,
        }) |text| {
            if (text.len == 0) {
                continue;
            }
            const delivery = wire.readDelivery(
                self.gpa,
                text,
                .{ .ctx = self, .of = methodOf },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => {
                    logging.writeFileOnly(.err, .client, "unreadable line from core: {s}", .{
                        text[0..@min(text.len, 200)],
                    });
                    return error.Untrusted;
                },
            };
            defer if (delivery.agent) |agent| self.gpa.free(agent);
            const message = delivery.message;
            const restarting_now = message == .restarting or (message == .response and
                message.response.outcome == .result and
                message.response.outcome.result == .restart and
                message.response.outcome.result.restart == .restarting);
            if (restarting_now) {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                guard.value.waiting.clearRetainingCapacity();
            }
            if (!client.send(delivery)) {
                message.deinit(self.gpa);
                return;
            }
        }
    }
};

/// The method of the request `id`, which its response answers now.
fn methodOf(ctx: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method) {
    const self: *ClientEnd = @ptrCast(@alignCast(ctx.?));
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const entry = guard.value.waiting.fetchRemove(id) orelse return null;
    return entry.value;
}

const testing = std.testing;

const Requests = protocol_testing.EventLog(Request);
const Messages = protocol_testing.EventLog(Message);

/// A core end that writes to memory.
const CoreFixture = struct {
    out: Io.Writer.Allocating,
    log: Io.Writer.Allocating,
    end: CoreEnd,

    fn init(self: *CoreFixture, io: Io) void {
        self.out = .init(testing.allocator);
        self.log = .init(testing.allocator);
        self.end = .{ .gpa = testing.allocator, .io = io, .out = .init(&self.out.writer), .log = &self.log.writer };
    }

    fn deinit(self: *CoreFixture) void {
        self.end.deinit();
        self.out.deinit();
        self.log.deinit();
        self.* = undefined;
    }
};

test "the core's end gives each request to the core in order" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":0,"method":"attach","params":{"version":1}}
        \\
        \\{"id":1,"method":"prompt_send","params":{"agent":"s","text":"hi\nthere"}}
        \\{"id":2,"method":"interrupt","params":"a"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    const got = requests.events.items;
    try testing.expectEqual(3, got.len);
    try testing.expectEqual(1, got[1].id);
    try testing.expectEqualStrings("hi\nthere", got[1].method.prompt_send.text);
    try testing.expectEqual(.interrupt, std.meta.activeTag(got[2].method));
    try testing.expectEqualStrings("", fixture.log.written());
}

test "a line that is not a request is reported and the next line still arrives" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":0,"method":"fly"}
        \\{"id":1,"method":"interrupt","params":"a"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);
    try testing.expectEqual(1, requests.events.items[0].id);
    try testing.expectEqualStrings("jig: not a request: {\"id\":0,\"method\":\"fly\"}\n", fixture.log.written());
}

test "a request with a readable id but no valid method or params gets an error" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":3,"method":"prompt_send","params":5}
        \\{"id":4,"method":"fly"}
        \\{"method":"interrupt"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    try testing.expectEqualStrings(
        \\{"id":3,"error":{"code":"invalid","message":""}}
        \\{"id":4,"error":{"code":"unsupported","message":""}}
        \\
    , fixture.out.written());
}

test "a line longer than the limit is reported and the next line still arrives" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    fixture.end.max_line = "{\"id\":1,\"method\":\"interrupt\",\"params\":\"a\"}".len;
    var in: Io.Reader = .fixed(
        \\{"id":0,"method":"prompt_send","params":"a prompt that is too long"}
        \\{"id":1,"method":"interrupt","params":"a"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);
    try testing.expectEqual(1, requests.events.items[0].id);
    try testing.expectEqualStrings("jig: a line is too long\n", fixture.log.written());
}

test "a last line that was cut is dropped" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":1,"method":"interrupt","params":"a"}
        \\{"id":2,"method":"interrupt","params":"a"}
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);
}

fn refuseRequest(_: *anyopaque, _: Request) bool {
    return false;
}

/// Hangs up the connection on its first request.
const HangingCore = struct {
    hangup: Hangup,

    fn sink(self: *HangingCore) protocol.Sink(Request, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: Request) bool {
        const self: *HangingCore = @ptrCast(@alignCast(ctx));
        request.deinit(testing.allocator);
        self.hangup.run(self.hangup.ctx);
        return true;
    }
};

test "a hangup ends serving a client whose input stays open" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    const pipe: TestPipe = try .open();
    defer pipe.read.close(testing.io);
    defer pipe.write.close(testing.io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(testing.io, &buffer);
    try pipe.write.writeStreamingAll(testing.io, "{\"id\":1,\"method\":\"interrupt\",\"params\":\"a\"}\n");

    var core: HangingCore = .{ .hangup = fixture.end.hangup() };
    try fixture.end.serveUntilHangup(&in.interface, core.sink());
}

test "refused request frees resources, reports error and closes connection" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();

    var in: Io.Reader = .fixed("{\"id\":1,\"method\":\"interrupt\",\"params\":\"s\"}\n");
    try testing.expectError(error.Refused, fixture.end.serve(&in, .{ .ctx = undefined, .sendFn = refuseRequest }));

    try testing.expectEqualStrings(
        "jig: the core refused the request: {\"id\":1,\"method\":\"interrupt\",\"params\":\"s\"}\n",
        fixture.log.written(),
    );
}

/// A core without room for a request until `room` is set.
const FullCore = struct {
    io: Io,
    waiting: Io.Event = .unset,
    room: std.atomic.Value(bool) = .init(false),
    requests: *Requests,

    fn sink(self: *FullCore) @TypeOf(self.requests.sink()) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: Request) bool {
        const self: *FullCore = @ptrCast(@alignCast(ctx));
        if (self.room.load(.acquire)) return self.requests.sink().send(request);
        self.waiting.set(self.io);
        var never: Io.Event = .unset;
        never.wait(self.io) catch self.io.recancel();
        return false;
    }
};

test "a request that waits for room when reading pauses reaches the core after reading resumes" {
    const io = testing.io;
    const pipe: TestPipe = try .open();
    defer pipe.read.close(io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(io, &buffer);
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var core: FullCore = .{ .io = io, .requests = &requests };
    try pipe.write.writeStreamingAll(io,
        \\{"id":1,"method":"interrupt","params":"a"}
        \\{"id":2,"method":"interrupt","params":"b"}
        \\
    );
    pipe.write.close(io);
    var serving = try io.concurrent(CoreEnd.serveUntilHangup, .{ &fixture.end, &in.interface, core.sink() });
    defer _ = serving.cancel(io) catch {};

    try core.waiting.wait(io);
    fixture.end.pauseReading();
    core.room.store(true, .release);
    fixture.end.readOn();

    try serving.await(io);
    requests.collect();
    try testing.expectEqual(2, requests.events.items.len);
    try testing.expectEqual(1, requests.events.items[0].id);
    try testing.expectEqual(2, requests.events.items[1].id);
    try testing.expectEqualStrings("", fixture.log.written());
}

test "a request that waits for room is freed when the client hangs up" {
    const io = testing.io;
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var core: FullCore = .{ .io = io, .requests = &requests };
    var in: Io.Reader = .fixed("{\"id\":1,\"method\":\"interrupt\",\"params\":\"a\"}\n");
    var serving = try io.concurrent(CoreEnd.serveUntilHangup, .{ &fixture.end, &in, core.sink() });
    defer _ = serving.cancel(io) catch {};

    try core.waiting.wait(io);
    const hangup = fixture.end.hangup();
    hangup.run(hangup.ctx);
    try serving.await(io);
    try testing.expectEqualStrings("", fixture.log.written());
}

test "the core's end writes each message as one line with its agent and frees it" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();

    const sink = fixture.end.sink();
    const delta: Message = .{ .text_delta = try testing.allocator.dupe(u8, "a\nb") };
    try testing.expect(sink.send(.{ .agent = "s/1", .message = delta }));
    try testing.expect(sink.send(.{ .message = .{ .replay_ended = .{} } }));

    try testing.expectEqualStrings(
        "{\"method\":\"text_delta\",\"agent\":\"s/1\",\"params\":\"a\\nb\"}\n" ++
            "{\"method\":\"replay_ended\",\"params\":{\"from\":null,\"to\":null,\"last\":null}}\n",
        fixture.out.written(),
    );
}

test "the client's end writes each request as one line and frees it" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();

    try testing.expect(
        end.sink().send(.{
            .id = 4,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, "s"),
                .text = try testing.allocator.dupe(u8, "hi"),
            } },
        }),
    );

    try testing.expectEqualStrings(
        "{\"id\":4,\"method\":\"prompt_send\",\"params\":{\"agent\":\"s\",\"text\":\"hi\"," ++
            "\"attachments\":[],\"audio\":null,\"medium\":\"text\",\"interrupt\":false}}\n",
        out.written(),
    );
}

test "the client's end forwards messages and stops on unreadable line" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();

    // The client asked something, so the end can decode the answer to it.
    try testing.expect(end.sink().send(.{ .id = 3, .method = .{ .interrupt = try testing.allocator.dupe(u8, "") } }));
    var in: Io.Reader = .fixed(
        \\{"method":"text_delta","params":"hi"}
        \\{"id":3,"result":null}
        \\{"method":"from_a_newer_core"}
        \\{"method":"text_delta","params":"later"}
        \\
    );
    try testing.expectError(error.Untrusted, end.pump(&in, messages.deliveries()));

    messages.collect();
    const got = messages.events.items;
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("hi", got[0].text_delta);
    try testing.expectEqual(protocol.Response{ .id = 3, .outcome = .{ .result = .interrupt } }, got[1].response);
}

test "an in-place reload response keeps concurrent waiting requests intact" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    try testing.expect(end.sink().send(.{ .id = 1, .method = .{ .interrupt = try testing.allocator.dupe(u8, "") } }));
    try testing.expect(end.sink().send(.{ .id = 2, .method = .{ .restart = .{} } }));

    var in: Io.Reader = .fixed(
        \\{"id":2,"result":{"reloaded":{}}}
        \\{"id":1,"result":null}
        \\
    );
    try end.pump(&in, messages.deliveries());

    messages.collect();
    const got = messages.events.items;
    try testing.expectEqual(2, got.len);
    try testing.expectEqualDeep(
        protocol.Response{ .id = 2, .outcome = .{ .result = .{ .restart = .reloaded } } },
        got[0].response,
    );
    try testing.expectEqualDeep(
        protocol.Response{ .id = 1, .outcome = .{ .result = .interrupt } },
        got[1].response,
    );
    try testing.expectEqual(0, end.state.inner.waiting.count());
}

test "a restart result ends the wait for the requests that the old core did not answer" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    try testing.expect(end.sink().send(.{ .id = 1, .method = .{ .interrupt = try testing.allocator.dupe(u8, "") } }));
    try testing.expect(end.sink().send(.{ .id = 2, .method = .{ .restart = .{} } }));
    try testing.expect(end.sink().send(.{ .id = 3, .method = .{ .restart = .{} } }));

    // A result that is not one fails only its request.
    var in: Io.Reader = .fixed(
        \\{"id":2,"result":true}
        \\{"id":3,"result":{"restarting":{}}}
        \\{"id":1,"result":null}
        \\
    );
    try testing.expectError(error.Untrusted, end.pump(&in, messages.deliveries()));

    messages.collect();
    const got = messages.events.items;
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(protocol.Response.Error.Code.unreadable, got[0].response.outcome.err.code);
    try testing.expectEqualDeep(
        protocol.Response{ .id = 3, .outcome = .{ .result = .{ .restart = .restarting } } },
        got[1].response,
    );
    try testing.expectEqual(0, end.state.inner.waiting.count());
}

test "after the client's end stops reading, it refuses requests before it writes them" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();

    var in: Io.Reader = .fixed("not a message\n");
    try testing.expectError(error.Untrusted, end.pump(&in, messages.deliveries()));

    try testing.expect(!end.sink().send(.{ .id = 1, .method = .{ .interrupt = "" } }));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(0, end.state.inner.waiting.count());
}

test "a request that cannot be written waits for no response" {
    var out: Io.Writer = .failing;
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out };
    defer end.deinit();

    try testing.expect(!end.sink().send(.{ .id = 1, .method = .{ .interrupt = "" } }));

    try testing.expectEqual(0, end.state.inner.waiting.count());
}

fn refuseMessage(_: *anyopaque, _: protocol.Delivery) bool {
    return false;
}

test "the client's end stops when the client refuses a message" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: ClientEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer };
    defer end.deinit();

    var in: Io.Reader = .fixed(
        "{\"method\":\"text_delta\",\"params\":\"hi\"}\n" ++
            "{\"method\":\"replay_ended\",\"params\":{\"from\":null,\"to\":null,\"last\":null}}\n",
    );
    try end.pump(&in, .{ .ctx = undefined, .sendFn = refuseMessage });

    try testing.expect(in.bufferedLen() > 0);
}

/// A pipe of the operating system.
pub const TestPipe = struct {
    read: Io.File,
    write: Io.File,

    pub fn open() !TestPipe {
        const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .read = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .write = .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
        };
    }
};

/// Test rig pairing a running core (scripted provider) with a client's end over
/// pipes. Do not move after `init`.
pub const TestLink = struct {
    io: Io,
    script: provider_testing.Scripted,
    core: *Core,
    link: ?*Connection = null,
    to_core: TestPipe,
    to_client: TestPipe,
    core_in: Io.File.Reader,
    core_out: Io.File.Writer,
    core_log: Io.Writer.Allocating,
    core_end: CoreEnd,
    serving: ?Io.Future(ServeError!void),
    client_in: Io.File.Reader,
    client_out: Io.File.Writer,
    client_end: ClientEnd,
    pumping: ?Io.Future(ReadError!void),
    // Small, so that most lines are longer than a buffer.
    buffers: [4][64]u8,

    const test_model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };

    pub fn init(self: *TestLink, io: Io, steps: []const provider_testing.Scripted.Step) !void {
        self.io = io;
        self.script = .init(io, steps);
        self.core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "fake", .provider = self.script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "system",
            .models = (&test_model)[0..1],
            .model = 0,
            .cwd = "/work",
        });
        try self.core.start();
        self.to_core = try .open();
        self.to_client = try .open();
        self.core_in = self.to_core.read.readerStreaming(io, &self.buffers[0]);
        self.core_out = self.to_client.write.writerStreaming(io, &self.buffers[1]);
        self.core_log = .init(testing.allocator);
        self.core_end = .{
            .gpa = testing.allocator,
            .io = io,
            .out = .init(&self.core_out.interface),
            .log = &self.core_log.writer,
        };
        const link = try self.core.connect(self.core_end.sink(), null);
        self.link = link;
        errdefer self.closeLink();
        self.serving = try io.concurrent(CoreEnd.serve, .{
            &self.core_end,
            &self.core_in.interface,
            link.requests(),
        });
        self.client_in = self.to_client.read.readerStreaming(io, &self.buffers[2]);
        self.client_out = self.to_core.write.writerStreaming(io, &self.buffers[3]);
        self.client_end = .{
            .gpa = testing.allocator,
            .io = io,
            .out = &self.client_out.interface,
        };
        self.pumping = null;
    }

    /// Starts the task that reads `client_in` and passes its messages to `client`.
    pub fn pump(self: *TestLink, client: protocol.Sink(protocol.Delivery, .blocking)) !void {
        self.pumping = try self.io.concurrent(ClientEnd.pump, .{
            &self.client_end,
            &self.client_in.interface,
            client,
        });
    }

    /// Ends the input of the core and waits until the core's end stops.
    pub fn hangUp(self: *TestLink) ServeError!void {
        var serving = self.serving orelse return;
        self.serving = null;
        self.to_core.write.close(self.io);
        defer self.closeLink();
        return serving.await(self.io);
    }

    fn closeLink(self: *TestLink) void {
        if (self.link) |link| link.close();
        self.link = null;
    }

    pub fn deinit(self: *TestLink) void {
        self.script.release();
        // ziglint-ignore: Z026
        self.hangUp() catch {};
        self.closeLink();
        self.core.deinit();
        self.to_client.write.close(self.io);
        // ziglint-ignore: Z026
        if (self.pumping) |*pumping| pumping.await(self.io) catch {};
        self.client_end.deinit();
        self.to_client.read.close(self.io);
        self.to_core.read.close(self.io);
        self.core_log.deinit();
        self.script.deinit();
        self.* = undefined;
    }
};

test "restart followed by trailing input answers busy and continues serving" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":1,"method":"restart"}
        \\{"id":2,"method":"interrupt","params":"a"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);
    try testing.expectEqual(2, requests.events.items[0].id);
    try testing.expectEqualStrings(
        "{\"id\":1,\"error\":{\"code\":\"busy\",\"message\":\"\"}}\n",
        fixture.out.written(),
    );
}

test "cancel restart does not reject trailing input or pause reading" {
    var fixture: CoreFixture = undefined;
    fixture.init(testing.io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = testing.io };
    defer requests.deinit();

    var in: Io.Reader = .fixed(
        \\{"id":1,"method":"restart","params":{"mode":"cancel"}}
        \\{"id":2,"method":"interrupt","params":"a"}
        \\
    );
    try fixture.end.serve(&in, requests.sink());

    requests.collect();
    try testing.expectEqual(2, requests.events.items.len);
    try testing.expectEqual(1, requests.events.items[0].id);
    try testing.expectEqual(.cancel, requests.events.items[0].method.restart.mode);
    try testing.expectEqual(2, requests.events.items[1].id);
    try testing.expectEqualStrings("", fixture.out.written());
}

test "a second client reaches the core through its socket and gets the transcript" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: Messages = .{ .io = io };
    defer messages.deinit();
    var watcher: Messages = .{ .io = io };
    defer watcher.deinit();
    var link: TestLink = undefined;
    try link.init(io, &.{.{ .text = &.{"pong"} }});
    defer link.deinit();
    try link.pump(messages.deliveries());
    const core = link.client_end.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 1);
    const root = try arena.dupe(u8, messages.events.items[0].response.outcome.result.attach.snapshot.session.id);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const dir = tmp.path();
    var socket_ui: SocketUi = .{ .core = link.core };
    const socket = try runtime.Socket.listen(testing.allocator, io, dir, .{ .ui = socket_ui.ui() });
    defer socket.destroy();
    const path = try Io.Dir.path.join(arena, &.{ dir, runtime.socket_name });
    const stream = try (try runtime.unixAddress(path)).connect(io);
    defer stream.close(io);
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    var client: ClientEnd = .{ .gpa = testing.allocator, .io = io, .out = &writer.interface };
    defer client.deinit();
    var pumping = try io.concurrent(ClientEnd.pump, .{ &client, &reader.interface, watcher.deliveries() });
    var stopped = false;
    defer if (!stopped) {
        socket.stop();
        pumping.await(io) catch {};
    };
    const subscribe: Request.Method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, root) } };
    try testing.expect(client.sink().send(.{ .id = 7, .method = subscribe }));
    const replay: Request.Method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, root) } };
    try testing.expect(client.sink().send(.{ .id = 8, .method = replay }));
    try watcher.waitFor(.replay_ended, 1);
    try testing.expect(core.send(.{ .id = 1, .method = .{ .prompt_send = .{
        .agent = try testing.allocator.dupe(u8, root),
        .text = try testing.allocator.dupe(u8, "ping"),
    } } }));
    try watcher.waitForRunEnds(1);
    socket.stop();
    stopped = true;
    try pumping.await(io);

    try testing.expectEqual(1, watcher.count(.user_message));
    try testing.expectEqualStrings("pong", try watcher.text(arena));
}

test "after a restart that the core refuses, the core's end reads on" {
    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var link: TestLink = undefined;
    try link.init(testing.io, &.{});
    defer link.deinit();
    try link.pump(messages.deliveries());

    const core = link.client_end.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 1);
    const attached = messages.events.items[0].response.outcome.result.attach;
    const root = try testing.allocator.dupe(u8, attached.snapshot.session.id);
    try testing.expect(core.send(.{ .id = 1, .method = .{ .restart = .{} } }));
    try messages.waitFor(.response, 2);
    try testing.expect(core.send(.{ .id = 2, .method = .{ .interrupt = root } }));
    try messages.waitFor(.response, 3);

    var responses: std.ArrayList(protocol.Response) = .empty;
    defer responses.deinit(testing.allocator);
    for (messages.events.items) |message| {
        if (message == .response) try responses.append(testing.allocator, message.response);
    }
    try testing.expectEqual(.restart_failed, responses.items[1].outcome.err.code);
    try testing.expectEqual(2, responses.items[2].id);
    try testing.expectEqual(.interrupt, responses.items[2].outcome.result);
}

test "after a restart, the core's end reads nothing more until it reads on" {
    const io = testing.io;
    var pipe: TestPipe = try .open();
    defer pipe.read.close(io);
    var write_open = true;
    defer if (write_open) pipe.write.close(io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(io, &buffer);
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var serving = try io.concurrent(CoreEnd.serve, .{ &fixture.end, &in.interface, requests.sink() });
    defer _ = serving.cancel(io) catch {};

    try pipe.write.writeStreamingAll(io, "{\"id\":1,\"method\":\"restart\"}\n");
    try requests.waitForLen(1);
    const restarted: protocol.Response = .{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } };
    try testing.expect(fixture.end.sink().send(.{ .message = .{ .response = restarted } }));
    try pipe.write.writeStreamingAll(io, "{\"id\":2,\"method\":\"interrupt\",\"params\":\"a\"}\n");
    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);

    fixture.end.readOn();
    try requests.waitForLen(2);
    try testing.expectEqual(2, requests.events.items[1].id);
    write_open = false;
    pipe.write.close(io);
    try serving.await(io);
}

test "a restart whose answer cannot be written ends the wait of the core's end" {
    const io = testing.io;
    var out: Io.Writer = .failing;
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    var end: CoreEnd = .{ .gpa = testing.allocator, .io = io, .out = .init(&out), .log = &log.writer };
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var in: Io.Reader = .fixed("{\"id\":1,\"method\":\"restart\"}\n");
    var serving = try io.concurrent(CoreEnd.serve, .{ &end, &in, requests.sink() });
    defer _ = serving.cancel(io) catch {};

    try requests.waitForLen(1);
    const busy: protocol.Response = .{ .id = 1, .outcome = .{ .err = .{ .code = .busy } } };
    try testing.expect(!end.sink().send(.{ .message = .{ .response = busy } }));
    try serving.await(io);
}

test "pauseReading right after a latched restart settles does not panic and pauses subsequent input" {
    const io = testing.io;
    var pipe: TestPipe = try .open();
    defer pipe.read.close(io);
    var write_open = true;
    defer if (write_open) pipe.write.close(io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(io, &buffer);
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var serving = try io.concurrent(
        CoreEnd.serveUntilHangup,
        .{ &fixture.end, &in.interface, requests.sink() },
    );
    defer _ = serving.cancel(io) catch {};

    var expected: usize = 0;
    for (0..32) |iter| {
        const restart_id: protocol.RequestId = @intCast(iter * 2 + 1);
        const next_id: protocol.RequestId = restart_id + 1;
        var restart_buf: [64]u8 = undefined;
        const restart_line = try std.mem.print(
            &restart_buf,
            "{{\"id\":{d},\"method\":\"restart\"}}\n",
            .{restart_id},
        );
        try pipe.write.writeStreamingAll(io, restart_line);
        expected += 1;
        try requests.waitForLen(expected);

        const reason = try testing.allocator.dupe(u8, "busy");
        const latched: protocol.Response = .{
            .id = restart_id,
            .outcome = .{ .result = .{ .restart = .{ .pending = reason } } },
        };
        try testing.expect(fixture.end.sink().send(.{ .message = .{ .response = latched } }));
        fixture.end.pauseReading();

        var next_buf: [64]u8 = undefined;
        const next_line = try std.mem.print(
            &next_buf,
            "{{\"id\":{d},\"method\":\"interrupt\",\"params\":\"a\"}}\n",
            .{next_id},
        );
        try pipe.write.writeStreamingAll(io, next_line);
        requests.collect();
        try testing.expectEqual(expected, requests.events.items.len);

        fixture.end.readOn();
        expected += 1;
        try requests.waitForLen(expected);
        try testing.expectEqual(next_id, requests.events.items[expected - 1].id);
    }

    write_open = false;
    pipe.write.close(io);
    try serving.await(io);
}

test "hangup while paused unblocks serveUntilHangup" {
    const io = testing.io;
    var pipe: TestPipe = try .open();
    defer pipe.read.close(io);
    defer pipe.write.close(io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(io, &buffer);
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var serving = try io.concurrent(
        CoreEnd.serveUntilHangup,
        .{ &fixture.end, &in.interface, requests.sink() },
    );
    defer _ = serving.cancel(io) catch {};

    try pipe.write.writeStreamingAll(io, "{\"id\":1,\"method\":\"interrupt\",\"params\":\"a\"}\n");
    try requests.waitForLen(1);

    fixture.end.pauseReading();
    const h = fixture.end.hangup();
    h.run(h.ctx);
    try serving.await(io);
}

test "pauseReading during a direct restart leaves the restart wait intact until readOn" {
    const io = testing.io;
    var pipe: TestPipe = try .open();
    defer pipe.read.close(io);
    var write_open = true;
    defer if (write_open) pipe.write.close(io);
    var buffer: [64]u8 = undefined;
    var in = pipe.read.readerStreaming(io, &buffer);
    var fixture: CoreFixture = undefined;
    fixture.init(io);
    defer fixture.deinit();
    var requests: Requests = .{ .io = io };
    defer requests.deinit();
    var serving = try io.concurrent(
        CoreEnd.serveUntilHangup,
        .{ &fixture.end, &in.interface, requests.sink() },
    );
    defer _ = serving.cancel(io) catch {};

    try pipe.write.writeStreamingAll(io, "{\"id\":1,\"method\":\"restart\"}\n");
    try requests.waitForLen(1);

    fixture.end.pauseReading();
    const restarting: protocol.Response = .{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } };
    try testing.expect(fixture.end.sink().send(.{ .message = .{ .response = restarting } }));

    try pipe.write.writeStreamingAll(io, "{\"id\":2,\"method\":\"interrupt\",\"params\":\"a\"}\n");
    requests.collect();
    try testing.expectEqual(1, requests.events.items.len);

    fixture.end.readOn();
    try requests.waitForLen(2);
    try testing.expectEqual(2, requests.events.items[1].id);

    write_open = false;
    pipe.write.close(io);
    try serving.await(io);
}

test "an accepted stop closes the core remote" {
    const io = testing.io;
    var messages: Messages = .{ .io = io };
    defer messages.deinit();
    var link: TestLink = undefined;
    try link.init(io, &.{});
    defer link.deinit();
    try link.pump(messages.deliveries());

    const core = link.client_end.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .stop }));
    try messages.waitFor(.response, 1);
    var serving = link.serving.?;
    link.serving = null;
    try serving.await(io);

    try testing.expectEqual(protocol.Response.Result.stop, messages.events.items[0].response.outcome.result);
}

test "a core behind pipes answers an attach, runs a prompt and stops when its input ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    var messages: Messages = .{ .io = testing.io };
    defer messages.deinit();
    var link: TestLink = undefined;
    try link.init(testing.io, &.{.{ .text = &.{ "po", "ng" } }});
    defer link.deinit();
    try link.pump(messages.deliveries());

    const core = link.client_end.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try messages.waitFor(.response, 1);
    const session = messages.events.items[0].response.outcome.result.attach.snapshot.session;
    try testing.expectEqualStrings("fake/model", session.model);
    try testing.expect(
        core.send(
            .{ .id = 1, .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, session.id) } } },
        ),
    );

    // Longer than every buffer on the way.
    const prompt = try testing.allocator.alloc(u8, 100_000);
    @memset(prompt, 'x');
    const agent = try testing.allocator.dupe(u8, session.id);
    try testing.expect(core.send(.{ .id = 2, .method = .{ .prompt_send = .{ .agent = agent, .text = prompt } } }));
    try messages.waitForRunEnds(1);
    try testing.expectEqualStrings("pong", try messages.text(arena_state.allocator()));
    try testing.expectEqual(100_000, link.script.requests.items[0].messages[0].user.text.len);

    try link.hangUp();
    try testing.expectEqualStrings("", link.core_log.written());
}

test "a TUI behind pipes shows the prompt and the reply of the core" {
    const tuis = @import("../tui/tui.zig");
    const vaxis = @import("vaxis");
    const io = testing.io;

    const tui = try tuis.Tui.init(testing.allocator, io);
    defer tui.deinit();
    var link: TestLink = undefined;
    try link.init(io, &.{.{ .text = &.{ "po", "ng" } }});
    defer link.deinit();
    try link.pump(tui.deliveries());

    try tui.attach(link.client_end.sink());
    try tui.awaitAttach();
    try tui.pane.editor.insert("ping");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    {
        var watchdog: helpers.Watchdog(tuis.Queue) = try .start(io, &tui.loop.queue);
        defer watchdog.stop();
        var running = false;
        var ended = false;
        while (!ended) {
            const event = try tui.loop.nextEvent();
            if (event == .core) if (protocol_testing.turnStateOf(event.core.message)) |now| switch (now.state) {
                .running => running = true,
                .idle => ended = running,
            };
            try testing.expect(try tui.handle(event));
        }
    }

    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("ping", items[0].user.text);
    try testing.expectEqualStrings("pong", items[1].assistant.text.items);
    try testing.expectEqualStrings("fake/model", tui.session.?.model);
}

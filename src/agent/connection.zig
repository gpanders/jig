//! A UI's connection to the core: where its requests go and where the core
//! sends what it has for the UI.

const std = @import("std");

const protocol = @import("../protocol.zig");
const agent = @import("agent.zig");
const Outbox = @import("Outbox.zig");

const UiSink = protocol.Sink(protocol.Message, .blocking);

/// The core's handle on a connection: an outbox that never blocks, and a
/// serial that no other connection of the core shares.
pub const Peer = struct {
    serial: u32,
    sink: Outbox.Sink,

    pub fn eql(self: Peer, other: Peer) bool {
        return self.serial == other.serial;
    }

    pub fn send(self: Peer, message: protocol.Message, budget: Outbox.Budget) void {
        _ = self.sink.send(.{ .message = .{ .message = message, .budget = budget } });
    }

    /// Asks for `marked` once the messages sent before now went to the UI.
    pub fn mark(self: Peer) void {
        _ = self.sink.send(.mark);
    }
};

/// A request and the connection that sent it.
pub const Incoming = struct {
    request: protocol.Request,
    from: Peer,

    pub fn deinit(self: Incoming, gpa: std.mem.Allocator) void {
        self.request.deinit(gpa);
    }
};

/// Ends a connection from a task that must not wait, as when its UI
/// stops reading. The connection's reader should then see its end.
pub const Hangup = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
};

pub const Connection = struct {
    core: *agent.Core,
    serial: u32,
    outbox: *Outbox,
    writer: std.Io.Future(void),
    hangup: ?Hangup,
    hung: std.atomic.Value(bool) = .init(false),

    /// Starts the writer of a connection to `ui`. Fails when no task is
    /// free. `close` ends it.
    pub fn open(
        core: *agent.Core,
        ui: UiSink,
        hangup: ?Hangup,
    ) error{ OutOfMemory, ConcurrencyUnavailable }!*Connection {
        const gpa = core.gpa;
        const self = try gpa.create(Connection);
        errdefer gpa.destroy(self);
        const outbox = try Outbox.create(gpa, core.io, ui, core.outbox_bytes, .{ .ctx = self, .run = report });
        errdefer outbox.destroy();
        self.* = .{ .core = core, .serial = core.serial(), .outbox = outbox, .writer = undefined, .hangup = hangup };
        self.writer = try core.io.concurrent(Outbox.write, .{outbox});
        return self;
    }

    /// Tells the core that the UI is gone, sends what waits for it, and
    /// frees the connection. Sends nothing more to a UI that went away or
    /// stopped reading. Call it once no more requests come, on the task
    /// that stops the core.
    pub fn close(self: *Connection) void {
        const core = self.core;
        core.disconnect(self.serial);
        self.outbox.close();
        if (self.hung.load(.acquire)) {
            self.writer.cancel(core.io);
        } else {
            self.writer.await(core.io);
        }
        self.outbox.destroy();
        core.gpa.destroy(self);
    }

    /// Where the UI sends its requests. Never blocks. Refuses a request when
    /// the core's inbox is full or the core stopped.
    pub fn requests(self: *Connection) protocol.Sink(protocol.Request, .nonblocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn peer(self: *Connection) Peer {
        return .{ .serial = self.serial, .sink = self.outbox.sink() };
    }

    fn send(ctx: *anyopaque, request: protocol.Request) bool {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        return self.core.receive(.{ .request = request, .from = self.peer() });
    }

    fn report(ctx: *anyopaque, news: Outbox.News) void {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        const core = self.core;
        switch (news) {
            .stale => core.events.putUncancelable(core.io, .{ .stale = self.serial }) catch unreachable,
            .marked => core.events.putUncancelable(core.io, .{ .marked = self.serial }) catch unreachable,
            .gone, .gave_up => {
                self.hung.store(true, .release);
                if (self.hangup) |hangup| hangup.run(hangup.ctx);
            },
        }
    }
};

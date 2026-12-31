//! A client's connection to the core: where its requests go and where the
//! core sends what it has for the client.

const std = @import("std");

const protocol = @import("../protocol/protocol.zig");
const Core = @import("core.zig").Core;
const Outbox = @import("Outbox.zig");

/// The core's handle on a connection: an outbox that never blocks, and a
/// serial that no other connection of the core shares.
pub const Peer = struct {
    serial: u32,
    outbox: *Outbox,

    pub fn eql(self: Peer, other: Peer) bool {
        return self.serial == other.serial;
    }

    pub fn send(self: Peer, message: protocol.Message, budget: Outbox.Budget) void {
        self.outbox.put(null, message, budget);
    }

    /// Sends `message` as part of the subscription to `agent`.
    pub fn sendFor(self: Peer, agent: []const u8, message: protocol.Message, budget: Outbox.Budget) void {
        self.outbox.put(agent, message, budget);
    }

    /// Notes that a message of kind `tag` for the client was lost.
    pub fn lose(self: Peer, tag: std.meta.Tag(protocol.Message)) void {
        self.outbox.lose(tag);
    }

    /// Asks for `marked` once the messages sent before now went to the client.
    pub fn mark(self: Peer) void {
        self.outbox.mark();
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

/// Ends a connection from a task that must not wait, as when its client
/// stops reading. The connection's reader should then see its end.
pub const Hangup = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
};

pub const Connection = struct {
    core: *Core,
    serial: u32,
    outbox: *Outbox,
    writer: std.Io.Future(void),
    hangup: ?Hangup,
    hung: std.atomic.Value(bool) = .init(false),

    /// Starts the writer of a connection to `client`. Fails when no task is
    /// free. `close` ends it.
    pub fn open(
        core: *Core,
        client: Outbox.ClientSink,
        hangup: ?Hangup,
    ) error{ OutOfMemory, ConcurrencyUnavailable }!*Connection {
        const gpa = core.gpa;
        const self = try gpa.create(Connection);
        errdefer gpa.destroy(self);
        const outbox = try Outbox.create(gpa, core.io, client, core.outbox_bytes, .{ .ctx = self, .run = report });
        errdefer outbox.destroy();
        self.* = .{ .core = core, .serial = core.serial(), .outbox = outbox, .writer = undefined, .hangup = hangup };
        self.writer = try core.io.concurrent(Outbox.write, .{outbox});
        return self;
    }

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

    /// Where the client sends its requests. `send` waits while the core's inbox
    /// is full. It returns false when the core stopped or the task was
    /// canceled. The cancelation stays pending.
    pub fn requests(self: *Connection) protocol.Sink(protocol.Request, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn peer(self: *Connection) Peer {
        return .{ .serial = self.serial, .outbox = self.outbox };
    }

    fn send(ctx: *anyopaque, request: protocol.Request) bool {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        const core = self.core;
        core.inbox.put(core.io, .{ .request = request, .from = self.peer() }) catch |err| {
            if (err == error.Canceled) core.io.recancel();
            return false;
        };
        return true;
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

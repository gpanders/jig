//! A UI's connection to the core: where its requests go and where the core
//! sends what it has for the UI.

const std = @import("std");

const protocol = @import("../protocol.zig");
const agent = @import("agent.zig");

const UiSink = protocol.Sink(protocol.Message, .blocking);

/// A request and the connection that sent it.
pub const Incoming = struct {
    request: protocol.Request,
    from: UiSink,

    pub fn deinit(self: Incoming, gpa: std.mem.Allocator) void {
        self.request.deinit(gpa);
    }
};

pub const Connection = struct {
    core: *agent.Core,
    ui: UiSink,

    /// Where the UI sends its requests. Never blocks. Refuses a request when
    /// the core's inbox is full or the core stopped.
    pub fn requests(self: *Connection) protocol.Sink(protocol.Request, .nonblocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: protocol.Request) bool {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        return self.core.receive(.{ .request = request, .from = self.ui });
    }
};

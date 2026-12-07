//! Completion callback for fire-and-forget asynchronous work.

const Ended = @This();

ctx: *anyopaque,
run: *const fn (ctx: *anyopaque) void,

pub const nobody: Ended = .{ .ctx = undefined, .run = ignore };

pub fn call(self: Ended) void {
    self.run(self.ctx);
}

fn ignore(_: *anyopaque) void {}

//! Tells that work which ran without its caller waiting ended.

const Ended = @This();

ctx: *anyopaque,
run: *const fn (ctx: *anyopaque) void,

/// Tells nobody.
pub const nobody: Ended = .{ .ctx = undefined, .run = ignore };

pub fn call(self: Ended) void {
    self.run(self.ctx);
}

fn ignore(_: *anyopaque) void {}

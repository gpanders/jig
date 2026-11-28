//! The worker tasks that the loop started. Counts those that have not
//! told the loop that they ended.

const std = @import("std");

const Io = std.Io;
const assert = std.debug.assert;

const Workers = @This();

group: Io.Group = .init,
working: u32 = 0,

/// Runs `function` on a task of its own. Fails when no task is free. The
/// worker counts as working until `ended`.
pub fn start(
    self: *Workers,
    io: Io,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) Io.ConcurrentError!void {
    try self.group.concurrent(io, function, args);
    self.working += 1;
}

/// Notes that a worker told the loop that it ended.
pub fn ended(self: *Workers) void {
    assert(self.working > 0);
    self.working -= 1;
}

pub fn idle(self: Workers) bool {
    return self.working == 0;
}

/// Waits for the tasks of the workers, once each told that it ended.
pub fn await(self: *Workers, io: Io) void {
    assert(self.idle());
    self.group.await(io) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
}

const testing = std.testing;

fn work(done: *Io.Event) void {
    done.set(testing.io);
}

test "a worker counts as working until it tells that it ended" {
    var workers: Workers = .{};
    var done: Io.Event = .unset;
    try workers.start(testing.io, work, .{&done});
    try testing.expect(!workers.idle());
    try done.wait(testing.io);
    try testing.expect(!workers.idle());
    workers.ended();
    try testing.expect(workers.idle());
    workers.await(testing.io);
}

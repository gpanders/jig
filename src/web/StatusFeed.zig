//! Sends the state of the live cores to each connected browser when it changes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const Bridge = @import("Bridge.zig");
const Cores = @import("Cores.zig");

const log = std.log.scoped(.web_status);
const interval: Io.Duration = .fromSeconds(2);

const StatusFeed = @This();

gpa: Allocator,
io: Io,
cores: *Cores,
bridge: *Bridge,
/// The last status as JSON. Empty while no browser is connected.
latest: Locked([]const u8) = .init(""),
stopping: std.atomic.Value(bool) = .init(false),
/// Set when a browser connects and on `stop`.
wake: Io.Event = .unset,

pub fn deinit(self: *StatusFeed) void {
    self.gpa.free(self.latest.inner);
    self.* = undefined;
}

/// Sends the last status to `client`, which the bridge must have connected.
pub fn add(self: *StatusFeed, client: *Bridge.Client) void {
    {
        const guard = self.latest.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.len > 0) send(client, guard.value.*);
    }
    self.wake.set(self.io);
}

/// Polls the cores while a browser is connected, until `stop`.
pub fn run(self: *StatusFeed) void {
    while (true) {
        self.wake.reset();
        if (self.stopping.load(.acquire)) return;
        if (!self.bridge.hasClients()) {
            self.clear();
            self.wake.wait(self.io) catch return;
            continue;
        }
        self.poll() catch |err| log.warn("cannot read the status of the cores: {t}", .{err});
        self.wake.waitTimeout(self.io, .{ .duration = .{
            .raw = interval,
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
    }
}

pub fn stop(self: *StatusFeed) void {
    self.stopping.store(true, .release);
    self.wake.set(self.io);
}

fn poll(self: *StatusFeed) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    try self.publish(try self.cores.liveStatusJson(arena_state.allocator()));
}

fn publish(self: *StatusFeed, status: []const u8) Allocator.Error!void {
    const guard = self.latest.lock(self.io);
    defer guard.unlock(self.io);
    if (std.mem.eql(u8, guard.value.*, status)) return;
    const copy = try self.gpa.dupe(u8, status);
    self.gpa.free(guard.value.*);
    guard.value.* = copy;
    const clients = self.bridge.snapshotClients();
    defer self.bridge.releaseSnapshot(clients);
    for (clients) |client| send(client, copy);
}

fn send(client: *Bridge.Client, status: []const u8) void {
    const copy = client.gpa.dupe(u8, status) catch |err| {
        log.warn("cannot send the status of the cores: {t}", .{err});
        return;
    };
    client.push(.{ .status = copy });
}

fn clear(self: *StatusFeed) void {
    const guard = self.latest.lock(self.io);
    defer guard.unlock(self.io);
    self.gpa.free(guard.value.*);
    guard.value.* = "";
}

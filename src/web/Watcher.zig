//! Polls the live cores and sends a push notification when a session needs
//! the user, fails, or finishes a long run.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const protocol = @import("../protocol/protocol.zig");
const runtime = @import("../runtime/runtime.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");
const Subscribers = @import("Subscribers.zig");

const log = std.log.scoped(.web_push);
const State = protocol.SessionInfo.State;
const interval: Io.Duration = .fromSeconds(2);
/// A shorter run ends without a notification.
const long_run_ms = 30 * std.time.ms_per_s;

const Watcher = @This();

gpa: Allocator,
io: Io,
runtime_parent: []const u8,
subscribers: *Subscribers,
sessions: std.ArrayList(Session) = .empty,
/// Whether a poll has recorded the sessions that were live at the start.
started: bool = false,
stopping: Io.Event = .unset,

const Session = struct {
    id: []const u8,
    state: State,
    /// When the current run was first seen.
    run_ms: ?i64,
    present: bool = true,
};

pub const Change = enum {
    waiting,
    failed,
    finished,

    fn summary(self: Change) []const u8 {
        return switch (self) {
            .waiting => "A session needs your answer",
            .failed => "A session failed",
            .finished => "A session finished",
        };
    }
};

pub fn deinit(self: *Watcher) void {
    self.clear();
    self.sessions.deinit(self.gpa);
    self.* = undefined;
}

/// Polls until `stop`.
pub fn run(self: *Watcher) void {
    while (!self.stopping.isSet()) {
        const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
        self.poll(now_ms) catch |err| switch (err) {
            error.Canceled => return,
            else => log.warn("cannot watch the sessions: {t}", .{err}),
        };
        self.stopping.waitTimeout(self.io, .{ .duration = .{
            .raw = interval,
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
    }
}

pub fn stop(self: *Watcher) void {
    self.stopping.set(self.io);
}

fn poll(self: *Watcher, now_ms: i64) !void {
    if (self.subscribers.isEmpty()) return self.clear();
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    for (try self.collect(arena_state.allocator(), now_ms)) |notification| {
        try self.subscribers.send(notification);
    }
}

/// Reads the state of each live core and returns the notifications to send.
fn collect(self: *Watcher, arena: Allocator, now_ms: i64) Allocator.Error![]const Subscribers.Notification {
    var pending: std.ArrayList(Subscribers.Notification) = .empty;
    for (self.sessions.items) |*session| session.present = false;
    for (try runtime.candidateCores(arena, self.io, self.runtime_parent)) |core| {
        const info = session_list.probeSocket(arena, self.io, core.socket) orelse {
            if (self.find(core.id)) |session| session.present = true;
            continue;
        };
        const change = try self.observe(core.id, info.state, now_ms) orelse continue;
        try pending.append(arena, .{
            .session = core.id,
            .title = if (info.title.len > 0) info.title else if (info.preview.len > 0) info.preview else "Untitled",
            .body = switch (change) {
                .waiting => if (info.activity.len > 0) info.activity else "Waiting for input",
                .failed => if (info.activity.len > 0) info.activity else "Run failed",
                .finished => "Finished",
            },
            .summary = change.summary(),
            .badge = 0,
        });
    }
    self.removeAbsent();
    self.started = true;
    for (pending.items) |*notification| notification.badge = self.waiting();
    return pending.items;
}

/// Records the state of session `id` and returns the change to notify about.
fn observe(self: *Watcher, id: []const u8, state: State, now_ms: i64) Allocator.Error!?Change {
    const known = self.find(id);
    const before: State = if (known) |session| session.state else if (self.started) .idle else state;
    var run_ms: ?i64 = if (known) |session| session.run_ms else null;
    if (state == .running and run_ms == null) run_ms = now_ms;
    const long = if (run_ms) |start_ms| now_ms - start_ms >= long_run_ms else false;
    if (state == .idle or state == .failed) run_ms = null;

    if (known) |session| {
        session.state = state;
        session.run_ms = run_ms;
        session.present = true;
    } else {
        const copy = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(copy);
        try self.sessions.append(self.gpa, .{ .id = copy, .state = state, .run_ms = run_ms });
    }

    if (state == before) return null;
    return switch (state) {
        .waiting => .waiting,
        .failed => .failed,
        .idle => if (long) .finished else null,
        .running => null,
    };
}

fn waiting(self: *const Watcher) u32 {
    var count: u32 = 0;
    for (self.sessions.items) |session| count += @intFromBool(session.state == .waiting);
    return count;
}

fn find(self: *Watcher, id: []const u8) ?*Session {
    for (self.sessions.items) |*session| {
        if (std.mem.eql(u8, session.id, id)) return session;
    }
    return null;
}

fn removeAbsent(self: *Watcher) void {
    var index: usize = 0;
    while (index < self.sessions.items.len) {
        if (self.sessions.items[index].present) {
            index += 1;
        } else {
            self.gpa.free(self.sessions.swapRemove(index).id);
        }
    }
}

fn clear(self: *Watcher) void {
    for (self.sessions.items) |session| self.gpa.free(session.id);
    self.sessions.clearRetainingCapacity();
    self.started = false;
}

const testing = std.testing;

fn expectChanges(io: Io, started: bool, steps: []const struct { i64, State, ?Change }) !void {
    var watcher: Watcher = .{
        .gpa = testing.allocator,
        .io = io,
        .runtime_parent = "",
        .subscribers = undefined,
        .started = started,
    };
    defer watcher.deinit();
    for (steps) |step| {
        const seconds, const state, const change = step;
        try testing.expectEqual(change, try watcher.observe("s", state, seconds * std.time.ms_per_s));
    }
}

test "push watcher: a session that starts to wait or fails is notified once" {
    try expectChanges(testing.io, true, &.{
        .{ 0, .running, null },
        .{ 2, .waiting, .waiting },
        .{ 4, .waiting, null },
        .{ 6, .running, null },
        .{ 8, .failed, .failed },
        .{ 10, .failed, null },
        .{ 12, .idle, null },
        .{ 14, .failed, .failed },
    });
    try expectChanges(testing.io, true, &.{.{ 0, .waiting, .waiting }});
}

test "push watcher: only a long run is notified when it finishes" {
    try expectChanges(testing.io, true, &.{ .{ 0, .running, null }, .{ 28, .idle, null } });
    try expectChanges(testing.io, true, &.{ .{ 0, .running, null }, .{ 30, .idle, .finished }, .{ 32, .idle, null } });
    try expectChanges(testing.io, true, &.{
        .{ 0, .running, null },
        .{ 10, .waiting, .waiting },
        .{ 20, .running, null },
        .{ 31, .idle, .finished },
        .{ 40, .running, null },
        .{ 42, .idle, null },
    });
    try expectChanges(testing.io, true, &.{ .{ 0, .idle, null }, .{ 2, .waiting, .waiting }, .{ 90, .idle, null } });
}

test "push watcher: the state of a session at the start is not notified" {
    for ([_]State{ .waiting, .failed, .idle }) |state| {
        try expectChanges(testing.io, false, &.{.{ 0, state, null }});
    }
}

const FakeCore = struct {
    io: Io,
    server: Io.net.Server,
    status: []const u8,

    fn serve(self: *FakeCore) void {
        while (true) {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var in: [512]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(self.io, &in);
            var writer = stream.writer(self.io, &out);
            _ = reader.interface.takeDelimiterInclusive('\n') catch continue;
            writer.interface.print("{{\"id\":0,\"result\":{{\"session\":{s}}}}}\n", .{self.status}) catch continue;
            writer.interface.flush() catch continue;
        }
    }
};

test "push watcher: a notification holds the session's title, activity and the number of waiting sessions" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const dir = try Io.Dir.path.join(arena, &.{ tmp.path(), "s1" });
    try Io.Dir.cwd().createDirPath(io, dir);
    const address = try runtime.unixAddress(try Io.Dir.path.join(arena, &.{ dir, "sock" }));

    var watcher: Watcher = .{
        .gpa = testing.allocator,
        .io = io,
        .runtime_parent = tmp.path(),
        .subscribers = undefined,
    };
    defer watcher.deinit();
    const steps = [_]struct { []const u8, []const Subscribers.Notification }{
        .{ "{\"id\":\"s1\",\"title\":\"Fix it\",\"state\":\"running\"}", &.{} },
        .{ "{\"id\":\"s1\",\"title\":\"Fix it\",\"state\":\"waiting\",\"activity\":\"Waiting for review\"}", &.{.{
            .session = "s1",
            .title = "Fix it",
            .body = "Waiting for review",
            .summary = "A session needs your answer",
            .badge = 1,
        }} },
        .{ "{\"id\":\"s1\",\"preview\":\"hello\",\"state\":\"failed\",\"activity\":\"No key\"}", &.{.{
            .session = "s1",
            .title = "hello",
            .body = "No key",
            .summary = "A session failed",
            .badge = 0,
        }} },
    };
    var core: FakeCore = .{ .io = io, .server = try address.listen(io, .{}), .status = "" };
    defer core.server.deinit(io);
    for (steps, 0..) |step, index| {
        core.status, const expected = step;
        var task = try io.concurrent(FakeCore.serve, .{&core});
        defer task.cancel(io);
        const now_ms: i64 = @intCast(index * 1000);
        try testing.expectEqualDeep(expected, try watcher.collect(arena, now_ms));
    }
    try Io.Dir.cwd().deleteTree(io, dir);
    try testing.expectEqual(0, (try watcher.collect(arena, 9000)).len);
    try testing.expectEqual(0, watcher.sessions.items.len);
}

//! Listens to the live cores and sends a push notification when a session
//! needs the user, fails, finishes a long run, or sends an alert.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");
const Subscribers = @import("Subscribers.zig");

const log = std.log.scoped(.web_push);
const State = protocol.SessionInfo.State;
/// How often to look for new cores and changed states. A state that ends
/// sooner can be missed.
const interval: Io.Duration = .fromSeconds(2);
/// A shorter run ends without a notification.
const long_run_ms = 30 * std.time.ms_per_s;
const max_line_bytes = 64 << 20;
/// The most alerts of a session that wait to be sent.
const max_alerts = 32;
const subscribe_id: protocol.RequestId = 1;
const status_id: protocol.RequestId = 2;

const Watcher = @This();

gpa: Allocator,
io: Io,
runtime_parent: []const u8,
subscribers: *Subscribers,
sessions: std.ArrayList(*Session) = .empty,
/// When the watcher started to watch, in Unix milliseconds. Null while it
/// does not watch.
since_ms: ?i64 = null,
wake: Io.Event = .unset,
stopping: std.atomic.Value(bool) = .init(false),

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

/// The states of a session over time.
const Progress = struct {
    /// Null before the first observation.
    state: ?State = null,
    /// When the current run was first seen.
    run_ms: ?i64 = null,
    /// Whether the session started while the watcher was watching.
    fresh: bool,

    /// Records `state` and returns the change to notify about.
    fn observe(self: *Progress, state: State, now_ms: i64) ?Change {
        const before = self.state orelse if (self.fresh) .idle else state;
        if (state == .running and self.run_ms == null) self.run_ms = now_ms;
        const long = if (self.run_ms) |start_ms| now_ms - start_ms >= long_run_ms else false;
        if (state == .idle or state == .failed) self.run_ms = null;
        self.state = state;
        if (state == before) return null;
        return switch (state) {
            .waiting => .waiting,
            .failed => .failed,
            .idle => if (long) .finished else null,
            .running => null,
        };
    }
};

/// The state of a core as its messages describe it.
const Live = struct {
    /// Whether the core has sent its whole current state.
    ready: bool = false,
    ended: bool = false,
    dialogs: std.ArrayList(Dialog) = .empty,
    running: std.ArrayList([]const u8) = .empty,
    /// The error of the root's last run. Null unless that run failed.
    failure: ?[]const u8 = null,
    alerts: std.ArrayList(protocol.Notice.Alert) = .empty,
    /// The time of the newest notice received.
    newest_ms: i64,
    /// Notices up to this time were received earlier.
    seen_ms: i64,

    const Dialog = struct { id: u32, text: []const u8 };

    fn deinit(self: *Live, gpa: Allocator) void {
        self.clearState(gpa);
        self.dialogs.deinit(gpa);
        self.running.deinit(gpa);
        for (self.alerts.items) |alert| freeAlert(gpa, alert);
        self.alerts.deinit(gpa);
        self.* = undefined;
    }

    /// Clears the state that the core sends again.
    fn clearState(self: *Live, gpa: Allocator) void {
        self.ready = false;
        self.seen_ms = self.newest_ms;
        for (self.dialogs.items) |dialog| gpa.free(dialog.text);
        self.dialogs.clearRetainingCapacity();
        for (self.running.items) |id| gpa.free(id);
        self.running.clearRetainingCapacity();
        if (self.failure) |text| gpa.free(text);
        self.failure = null;
    }

    fn state(self: *const Live) State {
        if (self.dialogs.items.len > 0) return .waiting;
        if (self.running.items.len > 0) return .running;
        return if (self.failure != null) .failed else .idle;
    }

    /// Records `message` and returns whether an alert was added.
    fn apply(self: *Live, gpa: Allocator, message: protocol.Message) Allocator.Error!bool {
        switch (message) {
            .messages_dropped => self.clearState(gpa),
            .dialog_opened => |dialog| try self.open(gpa, dialog),
            .dialog_closed => |id| for (self.dialogs.items, 0..) |dialog, index| {
                if (dialog.id != id) continue;
                gpa.free(self.dialogs.orderedRemove(index).text);
                break;
            },
            .agent_started, .agent_updated => |snapshot| try self.update(gpa, snapshot),
            .notice => |notice| {
                if (notice.time <= self.seen_ms) return false;
                self.newest_ms = @max(self.newest_ms, notice.time);
                const alert = notice.alert orelse return false;
                if (self.alerts.items.len >= max_alerts) return false;
                const title = if (alert.title) |title| try gpa.dupe(u8, title) else null;
                errdefer if (title) |text| gpa.free(text);
                const body = try gpa.dupe(u8, alert.body);
                errdefer gpa.free(body);
                try self.alerts.append(gpa, .{ .title = title, .body = body });
                return true;
            },
            else => {},
        }
        return false;
    }

    fn open(self: *Live, gpa: Allocator, dialog: protocol.Dialog) Allocator.Error!void {
        for (self.dialogs.items) |known| if (known.id == dialog.id) return;
        const text = try gpa.dupe(u8, questionOf(dialog));
        errdefer gpa.free(text);
        try self.dialogs.append(gpa, .{ .id = dialog.id, .text = text });
    }

    fn update(self: *Live, gpa: Allocator, snapshot: protocol.AgentSnapshot) Allocator.Error!void {
        const id = snapshot.agent.id;
        const index = for (self.running.items, 0..) |running, index| {
            if (std.mem.eql(u8, running, id)) break index;
        } else null;
        if (snapshot.state.started_ms == null) {
            if (index) |at| gpa.free(self.running.swapRemove(at));
        } else if (index == null) {
            const copy = try gpa.dupe(u8, id);
            errdefer gpa.free(copy);
            try self.running.append(gpa, copy);
        }
        if (snapshot.agent.parent.len > 0) return;
        if (self.failure) |text| gpa.free(text);
        self.failure = null;
        const ended = snapshot.state.ended orelse return;
        if (ended.reason == .failed) self.failure = try gpa.dupe(u8, ended.@"error" orelse "");
    }
};

/// The text of the first question of `dialog`, or its activity.
fn questionOf(dialog: protocol.Dialog) []const u8 {
    if (dialog.questions.len == 0) return dialog.activity;
    const question = dialog.questions[0];
    if (question.text.text.len > 0) return question.text.text;
    return if (question.header.len > 0) question.header else dialog.activity;
}

fn freeAlert(gpa: Allocator, alert: protocol.Notice.Alert) void {
    if (alert.title) |title| gpa.free(title);
    gpa.free(alert.body);
}

const Session = struct {
    watcher: *Watcher,
    id: []const u8,
    socket: []const u8,
    progress: Progress,
    present: bool = true,
    live: Locked(Live),
    task: ?Io.Future(void) = null,

    fn create(watcher: *Watcher, core: runtime.LiveCore, fresh: bool, since_ms: i64) Allocator.Error!*Session {
        const gpa = watcher.gpa;
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        const id = try gpa.dupe(u8, core.id);
        errdefer gpa.free(id);
        self.* = .{
            .watcher = watcher,
            .id = id,
            .socket = try gpa.dupe(u8, core.socket),
            .progress = .{ .fresh = fresh },
            .live = .init(.{ .newest_ms = since_ms, .seen_ms = since_ms }),
        };
        return self;
    }

    fn destroy(self: *Session) void {
        const gpa = self.watcher.gpa;
        if (self.task) |*task| task.cancel(self.watcher.io);
        self.live.inner.deinit(gpa);
        gpa.free(self.id);
        gpa.free(self.socket);
        gpa.destroy(self);
    }

    /// Starts to listen, or listens again after the connection ended.
    fn connect(self: *Session) void {
        const io = self.watcher.io;
        if (self.task) |*task| {
            {
                const guard = self.live.lock(io);
                defer guard.unlock(io);
                if (!guard.value.ended) return;
                guard.value.ended = false;
            }
            task.await(io);
        }
        self.task = io.concurrent(listen, .{self}) catch null;
    }

    fn listen(self: *Session) void {
        const io = self.watcher.io;
        self.receive() catch |err| log.debug("stopped listening to {s}: {t}", .{ self.id, err });
        const guard = self.live.lock(io);
        defer guard.unlock(io);
        guard.value.clearState(self.watcher.gpa);
        guard.value.ended = true;
    }

    fn receive(self: *Session) !void {
        const io = self.watcher.io;
        const gpa = self.watcher.gpa;
        const address = try runtime.unixAddress(self.socket);
        const stream = try address.connect(io);
        defer stream.close(io);
        var write_buf: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        try wire.writeRequest(&writer.interface, .{ .id = subscribe_id, .method = .{ .subscribe = .{
            .events = &.{ .notice, .dialog_opened, .dialog_closed, .agent_started, .agent_updated },
        } } });
        try requestStatus(&writer.interface);

        var read_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var line: Io.Writer.Allocating = .init(gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line_bytes));
            _ = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            const delivery = try wire.readDelivery(gpa, line.written(), .{ .of = methodOf });
            defer delivery.deinit(gpa);
            if (delivery.message == .messages_dropped) try requestStatus(&writer.interface);
            const alerted = blk: {
                const guard = self.live.lock(io);
                defer guard.unlock(io);
                if (delivery.message == .response) {
                    if (delivery.message.response.outcome == .err) return error.Refused;
                    if (delivery.message.response.id == status_id) guard.value.ready = true;
                    break :blk false;
                }
                break :blk try guard.value.apply(gpa, delivery.message);
            };
            if (alerted) self.watcher.wake.set(io);
        }
    }

    /// The response follows the current state that the core sends.
    fn requestStatus(writer: *Io.Writer) !void {
        try wire.writeRequest(writer, .{ .id = status_id, .method = .{ .status = .{} } });
        try writer.flush();
    }

    fn methodOf(_: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
        return switch (id) {
            subscribe_id => .subscribe,
            status_id => .status,
            else => null,
        };
    }

    /// Appends the notifications to send, without their badge.
    fn collect(
        self: *Session,
        arena: Allocator,
        pending: *std.ArrayList(Subscribers.Notification),
        now_ms: i64,
    ) Allocator.Error!void {
        const gpa = self.watcher.gpa;
        const io = self.watcher.io;
        var alerts: std.ArrayList(protocol.Notice.Alert) = .empty;
        defer {
            for (alerts.items) |alert| freeAlert(gpa, alert);
            alerts.deinit(gpa);
        }
        var text: []const u8 = "";
        const change = blk: {
            const guard = self.live.lock(io);
            defer guard.unlock(io);
            std.mem.swap(std.ArrayList(protocol.Notice.Alert), &alerts, &guard.value.alerts);
            if (!guard.value.ready) break :blk null;
            const state = guard.value.state();
            text = try arena.dupe(u8, switch (state) {
                .waiting => guard.value.dialogs.items[0].text,
                .failed => guard.value.failure orelse "",
                .running, .idle => "",
            });
            break :blk self.progress.observe(state, now_ms);
        };
        if (change == null and alerts.items.len == 0) return;

        const title = self.sessionTitle(arena);
        for (alerts.items) |alert| try pending.append(arena, .{
            .session = self.id,
            .title = if (alert.title) |own| try arena.dupe(u8, own) else title,
            .body = try arena.dupe(u8, alert.body),
            .summary = "A session sent an alert",
            .badge = 0,
        });
        const kind = change orelse return;
        try pending.append(arena, .{
            .session = self.id,
            .title = title,
            .body = if (text.len > 0) text else switch (kind) {
                .waiting => "Waiting for input",
                .failed => "Run failed",
                .finished => "Finished",
            },
            .summary = kind.summary(),
            .badge = 0,
        });
    }

    fn sessionTitle(self: *Session, arena: Allocator) []const u8 {
        const info = session_list.probeSocket(arena, self.watcher.io, self.socket) orelse return "Untitled";
        if (info.title.len > 0) return info.title;
        return if (info.preview.len > 0) info.preview else "Untitled";
    }
};

pub fn deinit(self: *Watcher) void {
    self.clear();
    self.sessions.deinit(self.gpa);
    self.* = undefined;
}

/// Watches until `stop`.
pub fn run(self: *Watcher) void {
    while (!self.stopping.load(.acquire)) {
        self.wake.reset();
        const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
        self.poll(now_ms) catch |err| switch (err) {
            error.Canceled => return,
            else => log.warn("cannot watch the sessions: {t}", .{err}),
        };
        if (self.stopping.load(.acquire)) return;
        self.wake.waitTimeout(self.io, .{ .duration = .{
            .raw = interval,
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
    }
}

pub fn stop(self: *Watcher) void {
    self.stopping.store(true, .release);
    self.wake.set(self.io);
}

fn poll(self: *Watcher, now_ms: i64) !void {
    if (self.subscribers.isEmpty()) return self.clear();
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    for (try self.collect(arena_state.allocator(), now_ms)) |notification| {
        try self.subscribers.send(notification);
    }
}

/// Listens to each live core and returns the notifications to send. They are
/// valid until the next call.
fn collect(self: *Watcher, arena: Allocator, now_ms: i64) Allocator.Error![]const Subscribers.Notification {
    const fresh = self.since_ms != null;
    const since_ms = self.since_ms orelse Io.Clock.real.now(self.io).toMilliseconds();
    self.since_ms = since_ms;
    for (self.sessions.items) |session| session.present = false;
    for (try runtime.candidateCores(arena, self.io, self.runtime_parent)) |core| {
        const session = self.find(core.id) orelse blk: {
            try self.sessions.ensureUnusedCapacity(self.gpa, 1);
            const created: *Session = try .create(self, core, fresh, since_ms);
            self.sessions.appendAssumeCapacity(created);
            break :blk created;
        };
        session.present = true;
        session.connect();
    }
    self.removeAbsent();

    var pending: std.ArrayList(Subscribers.Notification) = .empty;
    for (self.sessions.items) |session| try session.collect(arena, &pending, now_ms);
    for (pending.items) |*notification| notification.badge = self.waiting();
    return pending.items;
}

fn waiting(self: *const Watcher) u32 {
    var count: u32 = 0;
    for (self.sessions.items) |session| count += @intFromBool(session.progress.state == .waiting);
    return count;
}

fn find(self: *Watcher, id: []const u8) ?*Session {
    for (self.sessions.items) |session| {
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
            self.sessions.swapRemove(index).destroy();
        }
    }
}

fn clear(self: *Watcher) void {
    for (self.sessions.items) |session| session.destroy();
    self.sessions.clearRetainingCapacity();
    self.since_ms = null;
}

const testing = std.testing;

fn expectChanges(started: bool, steps: []const struct { i64, State, ?Change }) !void {
    var progress: Progress = .{ .fresh = started };
    for (steps) |step| {
        const seconds, const state, const change = step;
        try testing.expectEqual(change, progress.observe(state, seconds * std.time.ms_per_s));
    }
}

test "push watcher: a session that starts to wait or fails is notified once" {
    try expectChanges(true, &.{
        .{ 0, .running, null },
        .{ 2, .waiting, .waiting },
        .{ 4, .waiting, null },
        .{ 6, .running, null },
        .{ 8, .failed, .failed },
        .{ 10, .failed, null },
        .{ 12, .idle, null },
        .{ 14, .failed, .failed },
    });
    try expectChanges(true, &.{.{ 0, .waiting, .waiting }});
}

test "push watcher: only a long run is notified when it finishes" {
    try expectChanges(true, &.{ .{ 0, .running, null }, .{ 28, .idle, null } });
    try expectChanges(true, &.{ .{ 0, .running, null }, .{ 30, .idle, .finished }, .{ 32, .idle, null } });
    try expectChanges(true, &.{
        .{ 0, .running, null },
        .{ 10, .waiting, .waiting },
        .{ 20, .running, null },
        .{ 31, .idle, .finished },
        .{ 40, .running, null },
        .{ 42, .idle, null },
    });
    try expectChanges(true, &.{ .{ 0, .idle, null }, .{ 2, .waiting, .waiting }, .{ 90, .idle, null } });
}

test "push watcher: the state of a session at the start is not notified" {
    for ([_]State{ .waiting, .failed, .idle }) |state| {
        try expectChanges(false, &.{.{ 0, state, null }});
    }
}

/// A core that sends `state` to a subscriber, then each line put in `lines`.
const FakeCore = struct {
    io: Io,
    server: Io.net.Server,
    state: []const u8,
    lines: Io.Queue([]const u8),

    fn serve(self: *FakeCore) void {
        var group: Io.Group = .init;
        defer group.cancel(self.io);
        while (true) {
            const stream = self.server.accept(self.io) catch return;
            group.concurrent(self.io, answer, .{ self, stream }) catch return;
        }
    }

    fn answer(self: *FakeCore, stream: Io.net.Stream) void {
        defer stream.close(self.io);
        self.exchange(stream) catch return;
    }

    fn exchange(self: *FakeCore, stream: Io.net.Stream) !void {
        var in: [512]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(self.io, &in);
        var writer = stream.writer(self.io, &out);
        const first = try reader.interface.takeDelimiterInclusive('\n');
        const subscribes = std.mem.find(u8, first, "\"subscribe\"") != null;
        if (subscribes) {
            _ = try reader.interface.takeDelimiterInclusive('\n');
            try writer.interface.print("{{\"id\":1,\"result\":null}}\n{s}", .{self.state});
        }
        try writer.interface.print(
            "{{\"id\":{d},\"result\":{{\"session\":{{\"id\":\"s1\",\"title\":\"Fix it\"}}}}}}\n",
            .{@as(u8, if (subscribes) 2 else 0)},
        );
        try writer.interface.flush();
        while (subscribes) {
            const line = try self.lines.getOne(self.io);
            if (line.len == 0) return;
            try writer.interface.writeAll(line);
            try writer.interface.flush();
        }
    }
};

const Fixture = struct {
    tmp: helpers.TempDir,
    arena: std.heap.ArenaAllocator,
    buffer: [16][]const u8 = undefined,
    core: FakeCore,
    task: Io.Future(void),
    watcher: Watcher,

    fn start(self: *Fixture, io: Io, state: []const u8) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.tmp = try .init(io);
        errdefer self.tmp.cleanup();
        const arena = self.arena.allocator();
        const dir = try Io.Dir.path.join(arena, &.{ self.tmp.path(), "s1" });
        try Io.Dir.cwd().createDirPath(io, dir);
        const address = try runtime.unixAddress(try Io.Dir.path.join(arena, &.{ dir, "sock" }));
        self.core = .{
            .io = io,
            .server = try address.listen(io, .{}),
            .state = state,
            .lines = .init(&self.buffer),
        };
        errdefer self.core.server.deinit(io);
        self.watcher = .{
            .gpa = testing.allocator,
            .io = io,
            .runtime_parent = self.tmp.path(),
            .subscribers = undefined,
        };
        self.task = try io.concurrent(FakeCore.serve, .{&self.core});
    }

    fn deinit(self: *Fixture) void {
        const io = self.core.io;
        self.watcher.deinit();
        self.task.cancel(io);
        self.core.server.deinit(io);
        self.tmp.cleanup();
        self.arena.deinit();
        self.* = undefined;
    }

    fn send(self: *Fixture, line: []const u8) !void {
        try self.core.lines.putOne(self.core.io, line);
    }

    /// Collects until as many notifications arrived.
    fn expect(self: *Fixture, expected: []const Subscribers.Notification) !void {
        const io = self.core.io;
        var got: std.ArrayList(Subscribers.Notification) = .empty;
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + 10_000;
        while (got.items.len < expected.len) {
            if (Io.Clock.awake.now(io).toMilliseconds() > deadline) break;
            try got.appendSlice(self.arena.allocator(), try self.watcher.collect(self.arena.allocator(), 0));
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try testing.expectEqualDeep(expected, got.items);
    }

    fn waitReady(self: *Fixture) !void {
        const io = self.core.io;
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + 10_000;
        while (Io.Clock.awake.now(io).toMilliseconds() < deadline) {
            try testing.expectEqual(0, (try self.watcher.collect(self.arena.allocator(), 0)).len);
            if (self.watcher.find("s1")) |session| if (session.progress.state != null) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }
};

fn alertOf(text: []const u8, summary: []const u8, badge: u32) Subscribers.Notification {
    return .{ .session = "s1", .title = "Fix it", .body = text, .summary = summary, .badge = badge };
}

const root =
    "\"params\":{\"agent\":{\"id\":\"s1\",\"parent\":\"\",\"call_id\":\"\"," ++
    "\"name\":\"\",\"title\":\"\",\"cwd\":\"/\"},\"state\":";
const root_idle = "{\"method\":\"agent_started\"," ++ root ++ "{}}}\n";
const root_failed = "{\"method\":\"agent_updated\",\"agent\":\"s1\"," ++ root ++
    "{\"ended\":{\"reason\":\"failed\",\"time\":1,\"error\":\"No key\"}}}}\n";
const side_question = "{\"method\":\"dialog_opened\",\"params\":{\"id\":4,\"activity\":\"Waiting for input\"," ++
    "\"questions\":[{\"header\":\"Side\",\"text\":{\"text\":\"Left or right?\"}}]}}\n";

test "push watcher: a notification holds the question, the error and the number of waiting sessions" {
    var fixture: Fixture = undefined;
    try fixture.start(testing.io, root_idle);
    defer fixture.deinit();
    try fixture.waitReady();
    try fixture.send(side_question);
    try fixture.expect(&.{alertOf("Left or right?", "A session needs your answer", 1)});
    try fixture.send("{\"method\":\"dialog_closed\",\"params\":4}\n" ++ root_failed);
    try fixture.expect(&.{alertOf("No key", "A session failed", 0)});
}

test "push watcher: an alert is sent once, and alerts from before the start are not sent" {
    const io = testing.io;
    const now_ms = Io.Clock.real.now(io).toMilliseconds();
    var fixture: Fixture = undefined;
    var state: [512]u8 = undefined;
    const notices = try std.mem.print(&state,
        \\{{"method":"notice","params":{{"kind":"info","time":{d},"alert":{{"body":"Old"}}}}}}
        \\{{"method":"notice","params":{{"kind":"info","time":{d},"alert":{{"title":"CI","body":"Passed"}}}}}}
        \\{{"method":"notice","params":{{"kind":"info","time":{d}}}}}
        \\
    , .{ now_ms - 1000, now_ms + 60_000, now_ms + 60_001 });
    try fixture.start(io, notices);
    defer fixture.deinit();
    const passed: Subscribers.Notification = .{
        .session = "s1",
        .title = "CI",
        .body = "Passed",
        .summary = "A session sent an alert",
        .badge = 0,
    };
    try fixture.expect(&.{passed});

    try fixture.send("");
    var live: [256]u8 = undefined;
    try fixture.send(try std.mem.print(&live,
        \\{{"method":"notice","params":{{"kind":"info","time":{d},"alert":{{"body":"Deployed"}}}}}}
        \\
    , .{now_ms + 60_002}));
    try fixture.expect(&.{alertOf("Deployed", "A session sent an alert", 0)});
}

test "push watcher: a session without a core is removed" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.start(io, root_idle);
    defer fixture.deinit();
    try fixture.waitReady();
    try fixture.tmp.dir.deleteTree(io, "s1");
    try testing.expectEqual(0, (try fixture.watcher.collect(fixture.arena.allocator(), 0)).len);
    try testing.expectEqual(0, fixture.watcher.sessions.items.len);
}

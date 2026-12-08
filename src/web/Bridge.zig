//! Bridges each browser SSE connection to a Jig core's Unix socket as a
//! separate UI client.

const std = @import("std");

const Cores = @import("Cores.zig");
const runtime = @import("../runtime/runtime.zig");
const tripwire = @import("../base/tripwire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_queued_events: usize = 16_384;
const max_core_line_bytes: usize = 64 * 1024 * 1024;

pub const Event = union(enum) {
    hello: []u8,
    message: []u8,
    reload,
    end,

    pub fn deinit(self: Event, gpa: Allocator) void {
        switch (self) {
            .hello => |s| gpa.free(s),
            .message => |s| gpa.free(s),
            .reload, .end => {},
        }
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    bridge: *Bridge,
    token: [16]u8,
    fd: std.posix.fd_t,
    sock_path: []u8,
    session_id: []u8,
    was_spawned: bool,
    write_lock: Io.Mutex = .init,
    queue_lock: Io.Mutex = .init,
    queue_ready: Io.Event = .unset,
    queue_room: Io.Event = .unset,
    queue: std.ArrayList(Event) = .empty,
    queue_head: usize = 0,
    queue_closed: bool = false,
    closed: std.atomic.Value(bool) = .init(false),
    disconnect_started: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),
    reader_task: ?Io.Future(void) = null,
    queue_limit: usize = max_queued_events,

    pub fn tokenSlice(self: *const Client) []const u8 {
        return &self.token;
    }

    pub fn retain(self: *Client) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Client) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.gpa;
        const file: Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        file.close(self.io);
        for (self.queue.items[self.queue_head..]) |ev| ev.deinit(gpa);
        self.queue.deinit(gpa);
        if (self.sock_path.len > 0) gpa.free(self.sock_path);
        if (self.session_id.len > 0) gpa.free(self.session_id);
        self.* = undefined;
        gpa.destroy(self);
    }

    pub fn push(self: *Client, ev: Event) void {
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        const full = self.queue.items.len - self.queue_head >= self.queue_limit;
        if (self.queue_closed or (full and ev == .message)) {
            ev.deinit(self.gpa);
            return;
        }
        self.queue.append(self.gpa, ev) catch {
            ev.deinit(self.gpa);
            return;
        };
        self.queue_ready.set(self.io);
    }

    pub fn closeQueue(self: *Client) void {
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        self.queue_closed = true;
        self.queue_ready.set(self.io);
        self.queue_room.set(self.io);
    }

    /// Waits until the queue has room for a message, so that a browser that
    /// reads slowly slows the reads from the core instead of losing messages.
    /// Returns false when the queue closed.
    fn awaitRoom(self: *Client) bool {
        while (true) {
            self.queue_lock.lockUncancelable(self.io);
            if (self.queue_closed) {
                self.queue_lock.unlock(self.io);
                return false;
            }
            if (self.queue.items.len - self.queue_head < self.queue_limit) {
                self.queue_lock.unlock(self.io);
                return true;
            }
            self.queue_room.reset();
            self.queue_lock.unlock(self.io);
            self.queue_room.wait(self.io) catch return false;
        }
    }

    pub const PopResult = union(enum) {
        event: Event,
        timeout,
        closed,
    };

    fn popLocked(self: *Client) ?Event {
        std.debug.assert(self.queue_head <= self.queue.items.len);
        if (self.queue_head < self.queue.items.len) {
            const ev = self.queue.items[self.queue_head];
            self.queue_head += 1;
            self.queue_room.set(self.io);
            if (self.queue_head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.queue_head = 0;
            }
            return ev;
        }
        return null;
    }

    pub fn tryPop(self: *Client) ?Event {
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        return self.popLocked();
    }

    pub fn popTimeout(self: *Client, timeout_ms: u64) PopResult {
        const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        while (true) {
            self.queue_lock.lockUncancelable(self.io);
            if (self.popLocked()) |ev| {
                self.queue_lock.unlock(self.io);
                return .{ .event = ev };
            }
            if (self.queue_closed) {
                self.queue_lock.unlock(self.io);
                return .closed;
            }
            self.queue_ready.reset();
            self.queue_lock.unlock(self.io);

            const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) return .timeout;
            const remaining_ms: u64 = @intCast(deadline_ms - now_ms);
            self.queue_ready.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(@intCast(remaining_ms)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => return .timeout,
                error.Canceled => return .closed,
            };
        }
    }

    fn writeLine(self: *Client, json_line: []const u8) bool {
        self.write_lock.lockUncancelable(self.io);
        defer self.write_lock.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        const file: Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        var buf: [4096]u8 = undefined;
        var writer = file.writerStreaming(self.io, &buf);
        writer.interface.writeAll(json_line) catch return false;
        writer.interface.writeByte('\n') catch return false;
        writer.interface.flush() catch return false;
        return true;
    }

    fn shutdownSocket(self: *Client) void {
        _ = std.c.shutdown(self.fd, std.posix.SHUT.RDWR);
    }

    fn readLoop(self: *Client) void {
        const file: Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        var buf: [4096]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buf);
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();

        while (true) {
            line.clearRetainingCapacity();
            _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_core_line_bytes)) catch break;
            _ = reader.interface.takeByte() catch break;
            const trimmed = std.mem.trimEnd(u8, line.written(), "\r");
            if (trimmed.len == 0) continue;
            if (!self.awaitRoom()) break;
            const copy = self.gpa.dupe(u8, trimmed) catch continue;
            self.push(.{ .message = copy });
        }

        const expected = self.closed.load(.acquire) or self.bridge.stopping.load(.acquire);
        if (!expected) {
            const settled: Cores.Settle = if (self.bridge.cores) |cores|
                cores.settleSession(self.sock_path, self.session_id, self.was_spawned)
            else
                Cores.settleLive(self.io, self.sock_path, 2_000);
            if (settled == .end) {
                self.push(.end);
            }
            self.closeQueue();
        }
    }
};

const Bridge = @This();

gpa: Allocator,
io: Io,
runtime_parent: []const u8,
cores: ?*Cores = null,
disconnect_grace_ms: u64 = 2_000,
lock: Io.Mutex = .init,
clients: std.array_hash_map.String(*Client) = .empty,
stopping: std.atomic.Value(bool) = .init(false),
grace: Io.Group = .init,

pub fn init(target: *Bridge, gpa: Allocator, io: Io, runtime_parent: []const u8) void {
    target.* = .{
        .gpa = gpa,
        .io = io,
        .runtime_parent = runtime_parent,
    };
}

pub fn deinit(self: *Bridge) void {
    self.closeAll();
    self.grace.cancel(self.io);
    self.clients.deinit(self.gpa);
    self.* = undefined;
}

const connect_tw = tripwire.Module(enum {
    live_copy,
    alloc_client,
    stopping,
    clients_put,
    spawn_reader,
}, error{ OutOfMemory, Stopping, ConcurrencyUnavailable });

pub fn connect(self: *Bridge, arena: Allocator, sid: []const u8, target: Cores.Target) !*Client {
    if (self.stopping.load(.acquire)) return error.Stopping;
    const sock_path = try target.socketPath(arena, self.io, self.runtime_parent);
    const addr = try runtime.unixAddress(sock_path);
    const stream = try addr.connect(self.io);

    const client = initClient: {
        const fd = stream.socket.handle;
        errdefer {
            const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
            f.close(self.io);
        }

        try connect_tw.check(.live_copy);
        const sock_copy = try self.gpa.dupe(u8, sock_path);
        errdefer self.gpa.free(sock_copy);
        const sid_copy: []u8 = if (sid.len > 0) try self.gpa.dupe(u8, sid) else &.{};
        errdefer if (sid_copy.len > 0) self.gpa.free(sid_copy);

        try connect_tw.check(.alloc_client);
        const c = try self.gpa.create(Client);
        var raw_token: [8]u8 = undefined;
        self.io.random(&raw_token);
        c.* = .{
            .gpa = self.gpa,
            .io = self.io,
            .bridge = self,
            .token = std.fmt.bytesToHex(raw_token, .lower),
            .fd = fd,
            .sock_path = sock_copy,
            .session_id = sid_copy,
            .was_spawned = target == .spawned,
        };
        break :initClient c;
    };
    errdefer client.release();

    self.lock.lockUncancelable(self.io);
    if (self.stopping.load(.acquire)) {
        self.lock.unlock(self.io);
        return error.Stopping;
    }
    connect_tw.check(.stopping) catch |err| {
        self.lock.unlock(self.io);
        return err;
    };
    connect_tw.check(.clients_put) catch |err| {
        self.lock.unlock(self.io);
        return err;
    };
    self.clients.put(self.gpa, client.tokenSlice(), client) catch |err| {
        self.lock.unlock(self.io);
        return err;
    };
    self.lock.unlock(self.io);

    client.reader_task = blk: {
        connect_tw.check(.spawn_reader) catch |err| {
            self.lock.lockUncancelable(self.io);
            _ = self.clients.swapRemove(client.tokenSlice());
            self.lock.unlock(self.io);
            return err;
        };
        break :blk self.io.concurrent(Client.readLoop, .{client}) catch |err| {
            self.lock.lockUncancelable(self.io);
            _ = self.clients.swapRemove(client.tokenSlice());
            self.lock.unlock(self.io);
            return err;
        };
    };
    return client;
}

pub const SendResult = enum {
    ok,
    unknown_client,
    write_failed,
};

pub fn send(self: *Bridge, client_token: []const u8, json_line: []const u8) SendResult {
    self.lock.lockUncancelable(self.io);
    const client = self.clients.get(client_token);
    if (client) |c| c.retain();
    self.lock.unlock(self.io);

    const found = client orelse return .unknown_client;
    defer found.release();
    return if (found.writeLine(json_line)) .ok else .write_failed;
}

pub fn disconnect(self: *Bridge, client: *Client) void {
    self.lock.lockUncancelable(self.io);
    _ = self.clients.swapRemove(client.tokenSlice());
    const already = client.disconnect_started.swap(true, .acq_rel);
    const immediate = self.stopping.load(.acquire) or self.disconnect_grace_ms == 0;
    self.lock.unlock(self.io);
    if (already) return;

    if (immediate) {
        finishClient(client);
        return;
    }
    self.grace.concurrent(self.io, delayedFinish, .{ client, self.disconnect_grace_ms }) catch {
        finishClient(client);
    };
}

fn delayedFinish(client: *Client, grace_ms: u64) void {
    client.io.sleep(.fromMilliseconds(@intCast(grace_ms)), .awake) catch {}; // ziglint-ignore: Z026
    finishClient(client);
}

fn finishClient(client: *Client) void {
    client.closed.store(true, .release);
    client.shutdownSocket();
    client.closeQueue();
    if (client.reader_task) |*task| {
        task.cancel(client.io);
        client.reader_task = null;
    }
    client.release();
}

pub fn hasClients(self: *Bridge) bool {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    return self.clients.count() > 0;
}

pub fn notifyReload(self: *Bridge, timeout_ms: u64) void {
    self.stopping.store(true, .release);
    const snapshot = self.snapshotClients();
    defer self.releaseSnapshot(snapshot);
    for (snapshot) |client| {
        client.push(.reload);
        client.closeQueue();
    }
    const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
    while (Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms and self.hasClients()) {
        self.io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
}

pub fn endSessionOpaque(ctx: *anyopaque, sid: []const u8) void {
    const self: *Bridge = @ptrCast(@alignCast(ctx));
    self.endSession(sid);
}

pub fn endSession(self: *Bridge, sid: []const u8) void {
    if (sid.len == 0) return;
    const snapshot = self.snapshotClients();
    defer self.releaseSnapshot(snapshot);
    for (snapshot) |client| {
        if (!std.mem.eql(u8, client.session_id, sid)) continue;
        client.closed.store(true, .release);
        client.push(.end);
        client.closeQueue();
        client.shutdownSocket();
    }
}

pub fn closeAll(self: *Bridge) void {
    self.stopping.store(true, .release);
    const snapshot = self.snapshotClients();
    defer self.releaseSnapshot(snapshot);
    for (snapshot) |client| {
        client.closed.store(true, .release);
        client.closeQueue();
        client.shutdownSocket();
    }
}

fn snapshotClients(self: *Bridge) []*Client {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    const list = self.gpa.alloc(*Client, self.clients.count()) catch return &.{};
    for (self.clients.values(), 0..) |client, i| {
        client.retain();
        list[i] = client;
    }
    return list;
}

fn releaseSnapshot(self: *Bridge, snapshot: []*Client) void {
    for (snapshot) |client| client.release();
    if (snapshot.len > 0) self.gpa.free(snapshot);
}

const testing = std.testing;
const helpers = @import("../testing.zig");

test "a browser that reads slowly gets every message from the core" {
    const io = testing.io;
    var bridge: Bridge = undefined;
    bridge.init(testing.allocator, io, "");
    defer bridge.deinit();
    bridge.stopping.store(true, .release);
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const client = try testing.allocator.create(Client);
    client.* = .{
        .gpa = testing.allocator,
        .io = io,
        .bridge = &bridge,
        .token = @splat('0'),
        .fd = fds[0],
        .sock_path = &.{},
        .session_id = &.{},
        .was_spawned = false,
        .queue_limit = 4,
    };
    defer client.release();
    var reader = try io.concurrent(Client.readLoop, .{client});
    defer reader.cancel(io);

    const count = 64;
    {
        const core: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer core.close(io);
        var buffer: [256]u8 = undefined;
        var writer = core.writerStreaming(io, &buffer);
        for (0..count) |index| try writer.interface.print("{d}\n", .{index});
        try writer.interface.flush();
    }
    var expected: [8]u8 = undefined;
    for (0..count) |index| switch (client.popTimeout(10_000)) {
        .event => |event| {
            defer event.deinit(testing.allocator);
            try testing.expectEqualStrings(try std.mem.print(&expected, "{d}", .{index}), event.message);
        },
        .timeout, .closed => return error.TestUnexpectedResult,
    };
}

test "connect fails cleanly when the bridge is stopping" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    const addr = try runtime.unixAddress(sock_path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    var bridge: Bridge = undefined;
    bridge.init(testing.allocator, io, tmp.path());
    defer bridge.deinit();
    bridge.closeAll();

    try testing.expectError(error.Stopping, bridge.connect(arena, "", .{ .live = sock_path }));
}

test "connect cleans up across all tripwire failure points" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    const addr = try runtime.unixAddress(sock_path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    defer connect_tw.reset();
    for (std.meta.tags(connect_tw.FailPoint)) |point| {
        const expected: connect_tw.Error = switch (point) {
            .live_copy, .alloc_client, .clients_put => error.OutOfMemory,
            .stopping => error.Stopping,
            .spawn_reader => error.ConcurrencyUnavailable,
        };
        var bridge: Bridge = undefined;
        bridge.init(testing.allocator, io, tmp.path());
        defer bridge.deinit();

        connect_tw.errorAlways(point, expected);
        try testing.expectError(expected, bridge.connect(arena, "", .{ .live = sock_path }));
        try connect_tw.end(.reset);
        try testing.expect(!bridge.hasClients());
    }
}

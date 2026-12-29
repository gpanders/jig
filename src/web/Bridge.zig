//! Bridges each browser SSE connection to a Jig core's Unix socket as a
//! separate UI client.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const tripwire = @import("../base/tripwire.zig");
const runtime = @import("../runtime/runtime.zig");
const helpers = @import("../testing.zig");
const Cores = @import("Cores.zig");

const max_queued_events: usize = 16_384;
const max_core_line_bytes: usize = 64 * 1024 * 1024;

pub const Event = union(enum) {
    hello: []u8,
    message: []u8,
    status: []u8,
    reload,
    end,

    pub fn deinit(self: Event, gpa: Allocator) void {
        switch (self) {
            .hello => |s| gpa.free(s),
            .message => |s| gpa.free(s),
            .status => |s| gpa.free(s),
            .reload, .end => {},
        }
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    bridge: *Bridge,
    token: [16]u8,
    stream: Io.net.Stream,
    sock_path: []u8,
    session_id: []u8,
    was_spawned: bool,
    // lint-ignore: J012 -- serializes line writes to the core socket
    write_lock: Locked(void) = .init({}),
    queue: Locked(QueueState) = .init(.{}),
    closed: std.atomic.Value(bool) = .init(false),
    disconnect_started: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),
    reader_task: ?Io.Future(void) = null,
    queue_limit: usize = max_queued_events,

    const QueueState = struct {
        items: std.ArrayList(Event) = .empty,
        head: usize = 0,
        closed: bool = false,

        fn len(self: *const QueueState) usize {
            return self.items.items.len - self.head;
        }

        fn pop(self: *QueueState) ?Event {
            std.debug.assert(self.head <= self.items.items.len);
            if (self.head >= self.items.items.len) return null;
            const ev = self.items.items[self.head];
            self.head += 1;
            if (self.head == self.items.items.len) {
                self.items.clearRetainingCapacity();
                self.head = 0;
            }
            return ev;
        }
    };

    pub fn tokenSlice(self: *const Client) []const u8 {
        return &self.token;
    }

    pub fn retain(self: *Client) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Client) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.gpa;
        self.stream.close(self.io);
        for (self.queue.inner.items.items[self.queue.inner.head..]) |ev| ev.deinit(gpa);
        self.queue.inner.items.deinit(gpa);
        if (self.sock_path.len > 0) gpa.free(self.sock_path);
        if (self.session_id.len > 0) gpa.free(self.session_id);
        self.* = undefined;
        gpa.destroy(self);
    }

    pub fn push(self: *Client, ev: Event) void {
        const guard = self.queue.lock(self.io);
        defer guard.unlock(self.io);
        const full = guard.value.len() >= self.queue_limit;
        if (guard.value.closed or (full and ev == .message)) {
            ev.deinit(self.gpa);
            return;
        }
        guard.value.items.append(self.gpa, ev) catch {
            ev.deinit(self.gpa);
            return;
        };
        guard.broadcast(self.io);
    }

    pub fn closeQueue(self: *Client) void {
        const guard = self.queue.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.closed = true;
        guard.broadcast(self.io);
    }

    /// Waits until the queue has room for a message, so that a browser that
    /// reads slowly slows the reads from the core instead of losing messages.
    /// Returns false when the queue closed.
    fn awaitRoom(self: *Client) bool {
        const guard = self.queue.lock(self.io);
        defer guard.unlock(self.io);
        while (!guard.value.closed and guard.value.len() >= self.queue_limit) {
            guard.wait(self.io) catch return false;
        }
        return !guard.value.closed;
    }

    pub const PopResult = union(enum) {
        event: Event,
        timeout,
        closed,
    };

    pub fn tryPop(self: *Client) ?Event {
        const guard = self.queue.lock(self.io);
        defer guard.unlock(self.io);
        const ev = guard.value.pop() orelse return null;
        guard.broadcast(self.io);
        return ev;
    }

    pub fn popTimeout(self: *Client, timeout_ms: u64) PopResult {
        const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        const guard = self.queue.lock(self.io);
        defer guard.unlock(self.io);
        while (true) {
            if (guard.value.pop()) |ev| {
                guard.broadcast(self.io);
                return .{ .event = ev };
            }
            if (guard.value.closed) return .closed;
            const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) return .timeout;
            const remaining_ms: u64 = @intCast(deadline_ms - now_ms);
            guard.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(@intCast(remaining_ms)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => return .timeout,
                error.Canceled => return .closed,
            };
        }
    }

    fn writeLine(self: *Client, json_line: []const u8) bool {
        const guard = self.write_lock.lock(self.io);
        defer guard.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        var buf: [4096]u8 = undefined;
        var writer = self.stream.writer(self.io, &buf);
        writer.interface.writeAll(json_line) catch return false;
        writer.interface.writeByte('\n') catch return false;
        writer.interface.flush() catch return false;
        return true;
    }

    fn shutdownSocket(self: *Client) void {
        // ziglint-ignore: Z026
        self.stream.shutdown(self.io, .both) catch {};
    }

    fn readLoop(self: *Client) void {
        var buf: [4096]u8 = undefined;
        var reader = self.stream.reader(self.io, &buf);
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
clients: Locked(std.array_hash_map.String(*Client)) = .init(.empty),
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
    self.clients.inner.deinit(self.gpa);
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
        errdefer stream.close(self.io);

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
            .stream = stream,
            .sock_path = sock_copy,
            .session_id = sid_copy,
            .was_spawned = target == .spawned,
        };
        break :initClient c;
    };
    errdefer client.release();

    {
        const guard = self.clients.lock(self.io);
        defer guard.unlock(self.io);
        if (self.stopping.load(.acquire)) return error.Stopping;
        try connect_tw.check(.stopping);
        try connect_tw.check(.clients_put);
        try guard.value.put(self.gpa, client.tokenSlice(), client);
    }

    client.reader_task = blk: {
        connect_tw.check(.spawn_reader) catch |err| {
            const guard = self.clients.lock(self.io);
            defer guard.unlock(self.io);
            _ = guard.value.swapRemove(client.tokenSlice());
            return err;
        };
        break :blk self.io.concurrent(Client.readLoop, .{client}) catch |err| {
            const guard = self.clients.lock(self.io);
            defer guard.unlock(self.io);
            _ = guard.value.swapRemove(client.tokenSlice());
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
    const client = blk: {
        const guard = self.clients.lock(self.io);
        defer guard.unlock(self.io);
        const found = guard.value.get(client_token);
        if (found) |c| c.retain();
        break :blk found;
    };

    const found = client orelse return .unknown_client;
    defer found.release();
    return if (found.writeLine(json_line)) .ok else .write_failed;
}

pub fn disconnect(self: *Bridge, client: *Client) void {
    const already, const immediate = blk: {
        const guard = self.clients.lock(self.io);
        defer guard.unlock(self.io);
        _ = guard.value.swapRemove(client.tokenSlice());
        break :blk .{
            client.disconnect_started.swap(true, .acq_rel),
            self.stopping.load(.acquire) or self.disconnect_grace_ms == 0,
        };
    };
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
    const guard = self.clients.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.count() > 0;
}

pub fn hasClientsOpaque(ctx: *anyopaque) bool {
    const self: *Bridge = @ptrCast(@alignCast(ctx));
    return self.hasClients();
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

/// The connected clients. Pass the result to `releaseSnapshot`.
pub fn snapshotClients(self: *Bridge) []*Client {
    const guard = self.clients.lock(self.io);
    defer guard.unlock(self.io);
    const list = self.gpa.alloc(*Client, guard.value.count()) catch return &.{};
    for (guard.value.values(), 0..) |client, i| {
        client.retain();
        list[i] = client;
    }
    return list;
}

pub fn releaseSnapshot(self: *Bridge, snapshot: []*Client) void {
    for (snapshot) |client| client.release();
    if (snapshot.len > 0) self.gpa.free(snapshot);
}

const testing = std.testing;

fn checkSlowBrowser(io: Io, dir: []const u8) !void {
    var bridge: Bridge = undefined;
    bridge.init(testing.allocator, io, "");
    defer bridge.deinit();
    bridge.stopping.store(true, .release);
    var path: [Io.net.UnixAddress.max_len]u8 = undefined;
    const address = try runtime.unixAddress(try std.mem.print(&path, "{s}/sock", .{dir}));
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const ours = try address.connect(io);
    const core = try server.accept(io);
    const client = try testing.allocator.create(Client);
    client.* = .{
        .gpa = testing.allocator,
        .io = io,
        .bridge = &bridge,
        .token = @splat('0'),
        .stream = ours,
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
        defer core.close(io);
        var buffer: [256]u8 = undefined;
        var writer = core.writer(io, &buffer);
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

test "a browser that reads slowly gets every message from the core" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkSlowBrowser);
}

test "connect fails cleanly when the bridge is stopping" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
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

    var tmp: helpers.TempDir = try .init(io);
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

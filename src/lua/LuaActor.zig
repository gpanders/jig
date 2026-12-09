//! Single-owner actor task for a Lua VM.
//!
//! Callers submit requests to the actor's inbox. A request can yield while
//! waiting on background work so other requests continue running on the VM.

const std = @import("std");
const lua = @import("lua.zig");
const Latch = @import("../base/Latch.zig");

const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;
const helpers = @import("../testing.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = lua.c;
const State = lua.State;

const LuaActor = @This();

io: Io,
vm: *lua.Vm,
inbox: Inbox,
timers: ?Timers,
task: Io.Future(void),
running: ?*Request,
active: u32,

/// Timer callbacks driven by the actor loop between requests.
pub const Timers = struct {
    ctx: *anyopaque,
    /// Earliest due `.awake` timestamp, or null when no timer is armed.
    next_deadline: *const fn (ctx: *anyopaque) ?Io.Timestamp,
    /// Fires due timers and sweeps externally canceled timer state on the actor thread.
    tick: *const fn (ctx: *anyopaque) void,
};

/// Request category, used to pick the execution time budget.
pub const Kind = enum {
    render,
    rule,
    hook,
    /// Unbounded user-cancellable work (e.g. a tool call).
    task,

    pub fn budget(kind: Kind) ?Io.Duration {
        return switch (kind) {
            .render => .fromMilliseconds(50),
            .rule => .fromMilliseconds(500),
            .hook => .fromSeconds(10),
            .task => null,
        };
    }
};

/// Unit of Lua work executed on its own coroutine thread. Owned by the caller
/// until `done` is set (or until `ended` runs for `post`).
pub const Request = struct {
    kind: Kind,
    ctx: *anyopaque,
    /// Pushes the target function and its arguments and returns the argument
    /// count, or null if `start` completed the work itself. May raise Lua errors.
    start: *const fn (ctx: *anyopaque, state: State) ?u16,
    /// Reads `results` return values from the stack. May raise Lua errors; must not yield.
    finish: *const fn (ctx: *anyopaque, state: State, results: c_int) void,
    /// Optional teardown called on the actor thread when the request ends, whether
    /// it succeeded, failed, or was canceled.
    cleanup: ?*const fn (ctx: *anyopaque) void = null,
    abort: ?*const Latch = null,
    /// Arena used to allocate `failure`.
    arena: Allocator,
    /// Error message and traceback if the request failed.
    failure: ?[]const u8 = null,
    /// Stop reason if execution was interrupted or timed out, even if Lua caught the error.
    stopped: ?lua.Vm.Stop = null,
    /// Set by `call` when the caller stops waiting.
    cancel: Latch = .{},
    done: Io.Event = .unset,

    phase: Phase = .queued,
    thread: lua.Vm.Thread = undefined,
    base: c_int = 0,
    used: Io.Duration = .zero,
    wait: ?*Wait = null,
    /// Completion callback for `post` (replaces setting `done`). Runs on the
    /// actor outside Lua execution; may free `request` and must not `call`.
    ended: ?*const fn (request: *Request) void = null,
    next: ?*Request = null,

    const Phase = enum { queued, running, waiting, done };

    /// Returns the first line of `failure`.
    pub fn message(self: *const Request) ?[]const u8 {
        const failure = self.failure orelse return null;
        return mem.sliceTo(failure, '\n');
    }
};

/// Background work awaited by a yielded Lua request.
pub const Wait = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, io: Io) void,
    future: Io.Future(void) = undefined,
};

/// Starts the actor task. The actor exclusively owns `vm` until `deinit`.
pub fn init(self: *LuaActor, io: Io, vm: *lua.Vm, timers: ?Timers) Io.ConcurrentError!void {
    self.* = .{
        .io = io,
        .vm = vm,
        .inbox = .{},
        .timers = timers,
        .task = undefined,
        .running = null,
        .active = 0,
    };
    self.task = try io.concurrent(main, .{self});
}

/// Wakes the actor loop so it re-evaluates timers immediately.
pub fn wake(self: *LuaActor) void {
    self.inbox.wake(self.io);
}

/// Drains in-flight requests and stops the actor task. No new requests may be
/// submitted once `deinit` starts.
pub fn deinit(self: *LuaActor) void {
    self.inbox.close(self.io);
    self.task.await(self.io);
    self.* = undefined;
}

/// Runs `request` and blocks until completion. On caller cancellation, sets
/// `request.cancel` and keeps waiting until the actor finishes with `request`.
pub fn call(self: *LuaActor, request: *Request) void {
    assert(request.phase == .queued);
    assert(request.ended == null);
    assert(!request.done.isSet());
    self.inbox.put(self.io, request);
    request.done.wait(self.io) catch {
        request.cancel.set(self.io);
        request.done.waitUncancelable(self.io);
        self.io.recancel();
    };
}

/// Queues `request` without waiting. Calls `request.ended` on completion.
pub fn post(self: *LuaActor, request: *Request) void {
    assert(request.phase == .queued);
    assert(request.ended != null);
    self.inbox.put(self.io, request);
}

/// Returns whether the currently running Lua state can yield via `wait`.
pub fn canWait(self: *const LuaActor, state: State) bool {
    const request = self.running orelse return false;
    if (state != request.thread.state) return false;
    return c.lua_isyieldable(state) != 0;
}

/// Spawns `work` on a background task and yields the current request thread,
/// resuming in `k` with `context` once `work` finishes. Raises a Lua error if
/// `state` cannot yield.
pub fn wait(self: *LuaActor, state: State, work: *Wait, k: c.lua_KFunction, context: c.lua_KContext) c_int {
    const request = self.running orelse lua.raise(state, "cannot wait outside a request", .{});
    if (state != request.thread.state) {
        lua.raise(state, "cannot wait inside a coroutine", .{});
    }
    if (c.lua_isyieldable(state) == 0) {
        lua.raise(state, "cannot wait here", .{});
    }
    assert(request.wait == null);
    // The work can put the request back before `concurrent` returns.
    request.wait = work;
    request.phase = .waiting;
    work.future = self.io.concurrent(runWait, .{ self, request, work }) catch {
        request.wait = null;
        request.phase = .running;
        lua.raise(state, "cannot wait: no task is free", .{});
    };
    return c.lua_yieldk(state, 0, context, k);
}

fn runWait(self: *LuaActor, request: *Request, work: *Wait) void {
    work.run(work.ctx, self.io);
    self.inbox.put(self.io, request);
}

fn main(self: *LuaActor) void {
    while (true) {
        const deadline = if (self.timers) |timers| timers.next_deadline(timers.ctx) else null;
        switch (self.inbox.take(self.io, self.active, deadline)) {
            .request => |request| switch (request.phase) {
                .queued => self.begin(request),
                .waiting => self.proceed(request),
                .running, .done => unreachable,
            },
            .timeout, .woken => if (self.timers) |timers| timers.tick(timers.ctx),
            .closed => break,
        }
    }
    assert(self.active == 0);
}

/// Unbounded FIFO queue so background wait tasks can re-enqueue without deadlocking.
const Inbox = struct {
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    first: ?*Request = null,
    last: ?*Request = null,
    woken: bool = false,
    closed: bool = false,

    const Take = union(enum) {
        request: *Request,
        timeout,
        woken,
        closed,
    };

    /// After `close`, only resuming `.waiting` requests may be re-enqueued.
    fn put(self: *Inbox, io: Io, request: *Request) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) {
            assert(request.phase == .waiting);
        }
        assert(request.next == null);
        if (self.last) |last| {
            last.next = request;
        } else {
            self.first = request;
        }
        self.last = request;
        self.ready.signal(io);
    }

    fn wake(self: *Inbox, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.woken = true;
        self.ready.signal(io);
    }

    /// Returns the next request, a timer/wake notification, or `.closed` once
    /// closed with no `active` requests remaining.
    fn take(self: *Inbox, io: Io, active: u32, deadline: ?Io.Timestamp) Take {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.first) |request| {
                self.first = request.next;
                if (self.first == null) self.last = null;
                request.next = null;
                return .{ .request = request };
            }
            if (self.closed) {
                if (active == 0) return .closed;
                self.woken = false;
                self.ready.waitUncancelable(io, &self.mutex);
                continue;
            }
            if (self.woken) {
                self.woken = false;
                return .woken;
            }
            if (deadline) |at| {
                if (Io.Timestamp.now(io, .awake).nanoseconds >= at.nanoseconds) return .timeout;
                const prev = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(prev);
                const timeout: Io.Timeout = .{ .deadline = .{ .raw = at, .clock = .awake } };
                self.ready.waitTimeout(io, &self.mutex, timeout) catch |err| switch (err) {
                    error.Timeout => {
                        if (self.closed) continue;
                        return .timeout;
                    },
                    error.Canceled => unreachable,
                };
            } else {
                self.ready.waitUncancelable(io, &self.mutex);
            }
        }
    }

    fn close(self: *Inbox, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.ready.signal(io);
    }
};

fn begin(self: *LuaActor, request: *Request) void {
    // Only check `cancel`, not `abort`, so short hooks can still finish after an interrupt.
    if (request.cancel.isSet()) {
        request.stopped = .interrupted;
        return self.end(request, "interrupted");
    }
    request.thread = self.vm.newThread() catch return self.fail(request);
    self.active += 1;
    request.phase = .running;
    // Zero-upvalue C closures and light userdata do not allocate in Lua.
    c.lua_pushcclosure(request.thread.state, requestMain, 0);
    c.lua_pushlightuserdata(request.thread.state, request);
    self.proceedWith(request, 1);
}

fn proceed(self: *LuaActor, request: *Request) void {
    const work = request.wait.?;
    request.wait = null;
    work.future.await(self.io);
    request.phase = .running;
    self.proceedWith(request, 0);
}

fn proceedWith(self: *LuaActor, request: *Request, args: c_int) void {
    assert(request.phase == .running);
    assert(self.running == null);
    self.running = request;
    const started = Io.Timestamp.now(self.io, .awake);
    self.vm.abort = request.abort;
    self.vm.cancel = &request.cancel;
    self.vm.deadline = if (request.kind.budget()) |budget| started.addDuration(.{
        .nanoseconds = budget.nanoseconds - request.used.nanoseconds,
    }) else null;
    self.vm.stopped = null;
    const resumed = self.vm.resumeThread(request.thread, args);
    self.running = null;
    const elapsed_ns = started.untilNow(self.io, .awake).nanoseconds;
    if (elapsed_ns > 0) request.used.nanoseconds +|= elapsed_ns;
    if (self.vm.stopped) |stop| request.stopped = stop;
    self.vm.abort = null;
    self.vm.cancel = null;
    self.vm.deadline = null;
    const outcome = resumed catch return self.fail(request);
    switch (outcome) {
        .finished => self.end(request, null),
        .yielded => if (request.wait == null) {
            self.end(request, "Lua code yielded outside a coroutine");
        } else {
            assert(request.phase == .waiting);
        },
    }
}

fn fail(self: *LuaActor, request: *Request) void {
    const failure = self.vm.takeError();
    self.end(request, request.arena.dupe(u8, failure) catch "out of memory");
}

fn end(self: *LuaActor, request: *Request, failure: ?[]const u8) void {
    if (request.phase != .queued) {
        self.vm.release(request.thread);
        self.active -= 1;
    }
    if (request.cleanup) |cleanup| cleanup(request.ctx);
    request.failure = failure;
    request.phase = .done;
    // The caller may free the request from here on.
    if (request.ended) |ended| {
        ended(request);
    } else {
        request.done.set(self.io);
    }
}

fn requestMain(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const request: *Request = @ptrCast(@alignCast(c.lua_touserdata(state, 1).?));
    c.lua_settop(state, 0);
    const context: c.lua_KContext = @intCast(@intFromPtr(request));
    const args = request.start(request.ctx, state) orelse {
        request.base = c.lua_gettop(state);
        return finishRequest(state, c.LUA_OK, context);
    };
    request.base = c.lua_gettop(state) - args - 1;
    assert(request.base >= 0);
    c.lua_callk(state, args, c.LUA_MULTRET, context, finishRequest);
    return finishRequest(state, c.LUA_OK, context);
}

fn finishRequest(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null.?;
    const request: *Request = @ptrFromInt(@as(usize, @intCast(context)));
    const results = c.lua_gettop(state) - request.base;
    assert(results >= 0);
    request.finish(request.ctx, state, results);
    return 0;
}

test "a request runs its function and reads what it returns" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var script: Script = .{ .source = "return 40 + 2" };
        t.run(&script);

        try testing.expectEqual(null, script.request.failure);
        try testing.expectEqual(42, script.result.?);
    }
}

test "a request that fails gives its error with a traceback, and the next request runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var failing: Script = .{ .source = "local function inner() error('deep') end\ninner()" };
        t.run(&failing);
        try testing.expectStringStartsWith(failing.request.failure.?, "test:1: deep\nstack traceback:");
        try testing.expectEqualStrings("test:1: deep", failing.request.message().?);

        var next: Script = .{ .source = "return 2" };
        t.run(&next);
        try testing.expectEqual(2, next.result.?);
    }
}

test "a request that runs past its deadline fails, and the next request runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var endless: Script = .{ .source = "while true do end", .kind = .render };
        t.run(&endless);
        try testing.expectEqualStrings("timed out", endless.request.message().?);
        try testing.expectEqual(lua.Vm.Stop.timed_out, endless.request.stopped.?);

        var next: Script = .{ .source = "return 2", .kind = .render };
        t.run(&next);
        try testing.expectEqual(2, next.result.?);
    }
}

test "a request that is canceled before it starts does not run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var canceled: Script = .{ .source = "ran = true" };
        canceled.request.cancel.set(io);
        t.run(&canceled);
        try testing.expectEqualStrings("interrupted", canceled.request.message().?);

        var check: Script = .{ .source = "return ran and 1 or 0" };
        t.run(&check);
        try testing.expectEqual(0, check.result.?);
    }
}

test "a request stops when its abort is set while it runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var abort: Latch = .{};
        var endless: Script = .{ .source = "while true do end" };
        endless.request.abort = &abort;
        var caller = try io.concurrent(TestActor.run, .{ &t, &endless });
        abort.set(io);
        caller.await(io);
        try testing.expectEqualStrings("interrupted", endless.request.message().?);
        try testing.expectEqual(lua.Vm.Stop.interrupted, endless.request.stopped.?);
    }
}

test "a request waits for work on another task while other requests run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var waiting: Script = .{ .source = "return pause() + 1" };
        var caller = try io.concurrent(TestActor.run, .{ &t, &waiting });
        t.pause.started.waitUncancelable(io);

        var other: Script = .{ .source = "return 2" };
        t.run(&other);
        try testing.expectEqual(2, other.result.?);
        try testing.expect(!waiting.request.done.isSet());

        t.pause.gate.set(io);
        caller.await(io);
        try testing.expectEqual(null, waiting.request.failure);
        try testing.expectEqual(8, waiting.result.?);
    }
}

test "the time that a request waits does not count toward its deadline" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var waiting: Script = .{ .source = "return pause()", .kind = .render };
        var caller = try io.concurrent(TestActor.run, .{ &t, &waiting });
        t.pause.started.waitUncancelable(io);
        try Io.sleep(io, .fromMilliseconds(100), .awake);
        t.pause.gate.set(io);
        caller.await(io);
        try testing.expectEqual(null, waiting.request.failure);
        try testing.expectEqual(7, waiting.result.?);
    }
}

test "Lua code cannot wait inside a coroutine that it made or yield to jig" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var nested: Script = .{ .source = "return coroutine.wrap(function() return pause() end)()" };
        t.run(&nested);
        try testing.expect(mem.find(u8, nested.request.message().?, "cannot wait inside a coroutine") != null);
        try testing.expect(!t.pause.started.isSet());

        var yielding: Script = .{ .source = "coroutine.yield(1)" };
        t.run(&yielding);
        try testing.expectEqualStrings("Lua code yielded outside a coroutine", yielding.request.message().?);

        var next: Script = .{ .source = "return 2" };
        t.run(&next);
        try testing.expectEqual(2, next.result.?);
    }
}

test "a posted request runs while its caller goes on, and tells when it ended" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var waiting: Script = .{ .source = "return pause() + 1" };
        t.post(&waiting);
        t.pause.started.waitUncancelable(io);

        var other: Script = .{ .source = "return 2" };
        t.run(&other);
        try testing.expectEqual(2, other.result.?);

        t.pause.gate.set(io);
        waiting.finished.waitUncancelable(io);
        try testing.expectEqual(null, waiting.request.failure);
        try testing.expectEqual(8, waiting.result.?);
    }
}

test "the actor ends once a posted request that waits ended" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);

        var waiting: Script = .{ .source = "return pause()" };
        t.post(&waiting);
        t.pause.started.waitUncancelable(io);
        var ending = try io.concurrent(TestActor.deinitAfter, .{ &t, &t.pause.gate });
        ending.await(io);
        try testing.expect(waiting.finished.isSet());
        try testing.expectEqual(7, waiting.result.?);
    }
}

const TestActor = struct {
    arena_state: std.heap.ArenaAllocator,
    vm: *lua.Vm,
    actor: LuaActor,
    pause: Pause,

    const Pause = struct {
        started: Io.Event = .unset,
        gate: Io.Event = .unset,
        wait: Wait = undefined,

        fn run(ctx: *anyopaque, io: Io) void {
            const self: *Pause = @ptrCast(@alignCast(ctx));
            self.started.set(io);
            self.gate.waitUncancelable(io);
        }
    };

    fn init(self: *TestActor, io: Io) !void {
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.vm = try lua.Vm.create(testing.allocator, io, 16 * 1024 * 1024);
        errdefer self.vm.destroy();
        self.vm.hook_cost = .fromMicroseconds(10);
        self.pause = .{};
        self.pause.wait = .{ .ctx = &self.pause, .run = Pause.run };
        c.lua_pushlightuserdata(self.vm.state, self);
        c.lua_pushcclosure(self.vm.state, pauseFunction, 1);
        c.lua_setglobal(self.vm.state, "pause");
        try self.actor.init(io, self.vm, null);
    }

    fn deinit(self: *TestActor) void {
        self.actor.deinit();
        self.vm.destroy();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn deinitAfter(self: *TestActor, gate: *Io.Event) void {
        self.actor.inbox.close(self.actor.io);
        gate.set(self.actor.io);
        self.deinit();
    }

    fn run(self: *TestActor, script: *Script) void {
        self.prepare(script);
        self.actor.call(&script.request);
    }

    fn post(self: *TestActor, script: *Script) void {
        self.prepare(script);
        script.request.ended = Script.ended;
        self.actor.post(&script.request);
    }

    fn prepare(self: *TestActor, script: *Script) void {
        script.io = self.actor.io;
        script.request.ctx = script;
        script.request.kind = script.kind;
        script.request.arena = self.arena_state.allocator();
    }

    fn pauseFunction(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null.?;
        const self: *TestActor = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
        return self.actor.wait(state, &self.pause.wait, paused, 0);
    }

    fn paused(state: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
        c.lua_pushinteger(state, 7);
        return 1;
    }
};

const Script = struct {
    source: []const u8,
    kind: Kind = .task,
    result: ?i64 = null,
    request: Request = .{ .kind = .task, .ctx = undefined, .start = start, .finish = finish, .arena = undefined },
    finished: Io.Event = .unset,
    io: Io = undefined,

    fn ended(request: *Request) void {
        const self: *Script = @fieldParentPtr("request", request);
        self.finished.set(self.io);
    }

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (c.luaL_loadbufferx(state, self.source.ptr, self.source.len, "=test", "t") != c.LUA_OK) {
            _ = c.lua_error(state);
        }
        return 0;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (results > 0 and c.lua_isinteger(state, -1) != 0) {
            self.result = c.lua_tointegerx(state, -1, null);
        }
    }
};

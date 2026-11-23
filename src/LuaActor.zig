//! The task that runs all Lua code of a VM. Other tasks send it requests. The
//! Lua code of a request can wait for work on another task, and the requests
//! that come meanwhile run.

const std = @import("std");
const lua = @import("lua.zig");
const Abort = @import("abort.zig").Abort;

const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = lua.c;
const State = lua.State;

const LuaActor = @This();

io: Io,
vm: *lua.Vm,
inbox: Inbox,
task: Io.Future(void),
/// The request whose Lua code runs now.
running: ?*Request,
/// The requests that started and did not end. Only the actor uses it.
active: u32,

/// What a request does, which sets how long its Lua code may run.
pub const Kind = enum {
    /// Makes something for a UI to show.
    render,
    /// Decides for jig, such as a rule of the sandbox.
    rule,
    hook,
    /// Code that the user stops, such as a tool.
    task,

    fn budget(kind: Kind) ?Io.Duration {
        return switch (kind) {
            .render => .fromMilliseconds(50),
            .rule => .fromMilliseconds(500),
            .hook => .fromSeconds(10),
            .task => null,
        };
    }
};

/// Lua code that the actor runs for a caller, on a thread of its own. The
/// caller owns it until `done` is set.
pub const Request = struct {
    kind: Kind,
    ctx: *anyopaque,
    /// Pushes the function to call and its arguments and returns how many
    /// arguments it pushed. Returns null when it did the work itself. Runs on
    /// the thread of the request and can raise Lua errors.
    start: *const fn (ctx: *anyopaque, state: State) ?u16,
    /// Reads the `results` values on top of the stack after the function
    /// returned. Can raise Lua errors and must not wait.
    finish: *const fn (ctx: *anyopaque, state: State, results: u16) void,
    /// Stops the Lua code of the request too.
    abort: ?*const Abort = null,
    /// Where `failure` is kept.
    arena: Allocator,
    /// The error with its traceback, once the request failed.
    failure: ?[]const u8 = null,
    /// Why the Lua code was stopped, also when it caught the error.
    stopped: ?lua.Vm.Stop = null,
    /// Stops the Lua code of the request. A caller sets it when it stops
    /// waiting.
    cancel: Abort = .{},
    /// Set once the request ended. Then the actor no longer uses it.
    done: Io.Event = .unset,

    phase: Phase = .queued,
    thread: lua.Vm.Thread = undefined,
    /// The height of the stack below the function that `start` pushed.
    base: c_int = 0,
    /// How long its Lua code ran.
    used: Io.Duration = .zero,
    /// The work that the thread waits for.
    wait: ?*Wait = null,
    /// Runs on the actor once a request of `post` ended, in place of
    /// setting `done`. No Lua code runs meanwhile. It can free the request,
    /// and must not `call`.
    ended: ?*const fn (request: *Request) void = null,
    /// The next request in the inbox.
    next: ?*Request = null,

    const Phase = enum { queued, running, waiting, done };

    /// The first line of `failure`.
    pub fn message(self: *const Request) ?[]const u8 {
        const failure = self.failure orelse return null;
        return mem.sliceTo(failure, '\n');
    }
};

/// Work that the thread of a request waits for, on a task of its own.
pub const Wait = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, io: Io) void,
    future: Io.Future(void) = undefined,
};

/// Starts the task of the actor. Only it uses `vm` from now on, until
/// `deinit`.
pub fn init(self: *LuaActor, io: Io, vm: *lua.Vm) Io.ConcurrentError!void {
    self.* = .{
        .io = io,
        .vm = vm,
        .inbox = .{},
        .task = undefined,
        .running = null,
        .active = 0,
    };
    self.task = try io.concurrent(main, .{self});
}

/// Ends the task of the actor once the requests that it has ended. No
/// request may come from now on.
pub fn deinit(self: *LuaActor) void {
    self.inbox.close(self.io);
    self.task.await(self.io);
    self.* = undefined;
}

/// Runs `request` and waits until it ended. When the task that waits is
/// canceled, the request is canceled, and the wait goes on until it ended.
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

/// Runs `request` without waiting. Its `ended` runs once it ended.
pub fn post(self: *LuaActor, request: *Request) void {
    assert(request.phase == .queued);
    assert(request.ended != null);
    self.inbox.put(self.io, request);
}

/// Whether the Lua code that runs on `state` now can `wait`. Code that
/// cannot wait, such as a renderer or a coroutine of Lua code, has to do the
/// work itself.
pub fn canWait(self: *const LuaActor, state: State) bool {
    const request = self.running orelse return false;
    if (state != request.thread.state) return false;
    return c.lua_isyieldable(state) != 0;
}

/// Runs `work` on a task of its own while the thread of the request that
/// runs now waits. When the work ended, the thread goes on in `k`, which
/// gets `context`. A C function returns what this returns. Raises a Lua
/// error when the thread cannot wait.
pub fn wait(self: *LuaActor, state: State, work: *Wait, k: c.lua_KFunction, context: c.lua_KContext) c_int {
    const request = self.running orelse lua.raise(state, "cannot wait outside a request", .{});
    if (state != request.thread.state) {
        lua.raise(state, "cannot wait inside a coroutine", .{});
    }
    if (c.lua_isyieldable(state) == 0) {
        lua.raise(state, "cannot wait here", .{});
    }
    assert(request.wait == null);
    work.future = self.io.concurrent(runWait, .{ self, request, work }) catch {
        lua.raise(state, "cannot wait: no task is free", .{});
    };
    request.wait = work;
    return c.lua_yieldk(state, 0, context, k);
}

fn runWait(self: *LuaActor, request: *Request, work: *Wait) void {
    work.run(work.ctx, self.io);
    self.inbox.put(self.io, request);
}

fn main(self: *LuaActor) void {
    while (self.inbox.take(self.io, self.active)) |request| {
        switch (request.phase) {
            .queued => self.begin(request),
            .waiting => self.proceed(request),
            .running, .done => unreachable,
        }
    }
    assert(self.active == 0);
}

/// The requests for the actor, in order. A put never waits, so a task that
/// the actor waits for can put.
const Inbox = struct {
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    first: ?*Request = null,
    last: ?*Request = null,
    closed: bool = false,

    /// After `close`, only a request that waits comes back.
    fn put(self: *Inbox, io: Io, request: *Request) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        assert(!self.closed or request.phase == .waiting);
        assert(request.next == null);
        if (self.last) |last| {
            last.next = request;
        } else {
            self.first = request;
        }
        self.last = request;
        self.ready.signal(io);
    }

    /// The next request. Null once the inbox closed and is empty, and no
    /// request of the `active` ones can come back.
    fn take(self: *Inbox, io: Io, active: u32) ?*Request {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.first) |request| {
                self.first = request.next;
                if (self.first == null) self.last = null;
                request.next = null;
                return request;
            }
            if (self.closed and active == 0) return null;
            self.ready.waitUncancelable(io, &self.mutex);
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
    // A request whose abort is set still runs, so that a short hook can
    // finish after an interrupt.
    if (request.cancel.isSet()) {
        request.stopped = .interrupted;
        return self.end(request, "interrupted");
    }
    request.thread = self.vm.newThread() catch return self.fail(request);
    self.active += 1;
    request.phase = .running;
    // A C function without upvalues and a light userdata need no memory.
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
    request.used.nanoseconds += started.untilNow(self.io, .awake).nanoseconds;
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
            request.phase = .waiting;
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
    request.finish(request.ctx, state, @intCast(results));
    return 0;
}

test "a request runs its function and reads what it returns" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var script: Script = .{ .source = "return 40 + 2" };
    t.run(&script);

    try testing.expectEqual(null, script.request.failure);
    try testing.expectEqual(42, script.result.?);
}

test "a request that fails gives its error with a traceback, and the next request runs" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var failing: Script = .{ .source = "local function inner() error('deep') end\ninner()" };
    t.run(&failing);
    try testing.expectStringStartsWith(failing.request.failure.?, "test:1: deep\nstack traceback:");
    try testing.expectEqualStrings("test:1: deep", failing.request.message().?);

    var next: Script = .{ .source = "return 2" };
    t.run(&next);
    try testing.expectEqual(2, next.result.?);
}

test "a request that runs past its deadline fails, and the next request runs" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var endless: Script = .{ .source = "while true do end", .kind = .render };
    t.run(&endless);
    try testing.expectEqualStrings("timed out", endless.request.message().?);
    try testing.expectEqual(lua.Vm.Stop.timed_out, endless.request.stopped.?);

    var next: Script = .{ .source = "return 2", .kind = .render };
    t.run(&next);
    try testing.expectEqual(2, next.result.?);
}

test "a request that is canceled before it starts does not run" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var canceled: Script = .{ .source = "ran = true" };
    canceled.request.cancel.set(testing.io);
    t.run(&canceled);
    try testing.expectEqualStrings("interrupted", canceled.request.message().?);

    var check: Script = .{ .source = "return ran and 1 or 0" };
    t.run(&check);
    try testing.expectEqual(0, check.result.?);
}

test "a request stops when its abort is set while it runs" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var abort: Abort = .{};
    var endless: Script = .{ .source = "while true do end" };
    endless.request.abort = &abort;
    var caller = try testing.io.concurrent(TestActor.run, .{ &t, &endless });
    abort.set(testing.io);
    caller.await(testing.io);
    try testing.expectEqualStrings("interrupted", endless.request.message().?);
    try testing.expectEqual(lua.Vm.Stop.interrupted, endless.request.stopped.?);
}

test "a request waits for work on another task while other requests run" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var waiting: Script = .{ .source = "return pause() + 1" };
    var caller = try testing.io.concurrent(TestActor.run, .{ &t, &waiting });
    t.pause.started.waitUncancelable(testing.io);

    var other: Script = .{ .source = "return 2" };
    t.run(&other);
    try testing.expectEqual(2, other.result.?);
    try testing.expect(!waiting.request.done.isSet());

    t.pause.gate.set(testing.io);
    caller.await(testing.io);
    try testing.expectEqual(null, waiting.request.failure);
    try testing.expectEqual(8, waiting.result.?);
}

test "the time that a request waits does not count toward its deadline" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var waiting: Script = .{ .source = "return pause()", .kind = .render };
    var caller = try testing.io.concurrent(TestActor.run, .{ &t, &waiting });
    t.pause.started.waitUncancelable(testing.io);
    try Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    t.pause.gate.set(testing.io);
    caller.await(testing.io);
    try testing.expectEqual(null, waiting.request.failure);
    try testing.expectEqual(7, waiting.result.?);
}

test "Lua code cannot wait inside a coroutine of its own or yield to jig" {
    var t: TestActor = undefined;
    try t.init();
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

test "a posted request runs while its caller goes on, and tells when it ended" {
    var t: TestActor = undefined;
    try t.init();
    defer t.deinit();

    var waiting: Script = .{ .source = "return pause() + 1" };
    t.post(&waiting);
    t.pause.started.waitUncancelable(testing.io);

    var other: Script = .{ .source = "return 2" };
    t.run(&other);
    try testing.expectEqual(2, other.result.?);

    t.pause.gate.set(testing.io);
    waiting.finished.waitUncancelable(testing.io);
    try testing.expectEqual(null, waiting.request.failure);
    try testing.expectEqual(8, waiting.result.?);
}

test "the actor ends once a posted request that waits ended" {
    var t: TestActor = undefined;
    try t.init();

    var waiting: Script = .{ .source = "return pause()" };
    t.post(&waiting);
    t.pause.started.waitUncancelable(testing.io);
    var ending = try testing.io.concurrent(TestActor.deinitAfter, .{ &t, &t.pause.gate });
    ending.await(testing.io);
    try testing.expect(waiting.finished.isSet());
    try testing.expectEqual(7, waiting.result.?);
}

/// An actor of a VM with `pause`, a function that waits until the test opens
/// its gate and then returns 7.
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

    fn init(self: *TestActor) !void {
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.vm = try lua.Vm.create(testing.allocator, testing.io, 16 * 1024 * 1024);
        errdefer self.vm.destroy();
        self.pause = .{};
        self.pause.wait = .{ .ctx = &self.pause, .run = Pause.run };
        c.lua_pushlightuserdata(self.vm.state, self);
        c.lua_pushcclosure(self.vm.state, pauseFunction, 1);
        c.lua_setglobal(self.vm.state, "pause");
        try self.actor.init(testing.io, self.vm);
    }

    fn deinit(self: *TestActor) void {
        self.actor.deinit();
        self.vm.destroy();
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Opens `gate` once the actor began to end, and ends it.
    fn deinitAfter(self: *TestActor, gate: *Io.Event) void {
        self.actor.inbox.close(testing.io);
        gate.set(testing.io);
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

/// A request that runs a chunk of Lua and keeps the integer that it returns.
const Script = struct {
    source: []const u8,
    kind: Kind = .task,
    result: ?i64 = null,
    request: Request = .{ .kind = .task, .ctx = undefined, .start = start, .finish = finish, .arena = undefined },
    /// Set once a posted script ended.
    finished: Io.Event = .unset,

    fn ended(request: *Request) void {
        const self: *Script = @fieldParentPtr("request", request);
        self.finished.set(testing.io);
    }

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (c.luaL_loadbufferx(state, self.source.ptr, self.source.len, "=test", "t") != c.LUA_OK) {
            _ = c.lua_error(state);
        }
        return 0;
    }

    fn finish(ctx: *anyopaque, state: State, results: u16) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (results > 0 and c.lua_isinteger(state, -1) != 0) {
            self.result = c.lua_tointegerx(state, -1, null);
        }
    }
};

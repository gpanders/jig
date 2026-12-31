//! Single-owner actor task for a Lua VM.
//!
//! Callers submit requests to the actor's inbox. A request can yield while
//! waiting on background work so other requests continue running on the VM.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const helpers = @import("../testing.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;

const LuaActor = @This();

/// Maximum live child tasks allowed concurrently under one root request.
pub const max_live_tasks: u32 = 256;
/// Maximum background `Wait` operations running concurrently under one root request.
pub const max_concurrent_waits: u32 = 16;

io: Io,
vm: *lua.Vm,
inbox: Inbox,
timers: ?Timers,
task: Io.Future(void),
running: ?*Request,
active: u32,
next_root_id: u64,
awaiting_head: ?*AwaitState,
roots_head: ?*Request,

/// Timer callbacks driven by the actor loop between requests.
pub const Timers = struct {
    ctx: *anyopaque,
    /// Earliest due `.awake` timestamp, or null when no timer is armed.
    next_deadline: *const fn (ctx: *anyopaque) ?Io.Timestamp,
    /// Fires due timers on the actor thread.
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

/// Memory for a request without a bounded lifetime. An allocation stays valid
/// until the second time that the request resumes after a wait.
pub const RotatingMemory = struct {
    arenas: [2]std.heap.ArenaAllocator,
    current: u1 = 0,

    pub fn init(gpa: Allocator) RotatingMemory {
        return .{ .arenas = .{ .init(gpa), .init(gpa) } };
    }

    pub fn deinit(self: *RotatingMemory) void {
        for (&self.arenas) |*arena| arena.deinit();
        self.* = undefined;
    }

    fn rotate(self: *RotatingMemory) Allocator {
        self.current ^= 1;
        const arena = &self.arenas[self.current];
        _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
        return arena.allocator();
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
    /// Optional teardown run on a background task after Lua and all child tasks
    /// finish, before the request enters `.done`.
    teardown: ?*const fn (ctx: *anyopaque, io: Io) void = null,
    abort: ?*const Latch = null,
    /// Arena used to allocate `failure`.
    arena: Allocator,
    /// Provides `arena` when set.
    memory: ?RotatingMemory = null,
    /// Error message and traceback if the request failed.
    failure: ?[]const u8 = null,
    /// Stop reason if execution was interrupted or timed out, even if Lua caught the error.
    stopped: ?lua.Vm.Stop = null,
    /// Set by `call` when the caller stops waiting, or by `cancelRequest`.
    cancel: Latch = .{},
    done: Io.Event = .unset,

    /// Whether this root request is a background task. A cancel ends its waits
    /// with an error, as for a child request. The time budget of the request and
    /// its children starts again after each wait.
    is_task: bool = false,
    /// Whether another request waited for this one when it ended.
    awaited: bool = false,

    parent: ?*Request = null,
    children: ?*Request = null,
    sibling: ?*Request = null,
    root_id: u64 = 0,
    live_tasks: u32 = 0,
    active_waits: u32 = 0,
    queued_waits_head: ?*Request = null,
    queued_waits_tail: ?*Request = null,
    wait_next: ?*Request = null,
    wait_started: bool = false,
    async_wait: ?*AwaitState = null,
    teardown_future: Io.Future(void) = undefined,
    pending_failure: ?[]const u8 = null,
    has_thread: bool = false,
    counted_active: bool = false,
    root_prev: ?*Request = null,
    root_next: ?*Request = null,
    linked_root: bool = false,

    phase: Phase = .queued,
    thread: lua.Vm.Thread = undefined,
    base: c_int = 0,
    used: Io.Duration = .zero,
    wait: ?*Wait = null,
    /// Completion callback for `post` or child tasks (replaces setting `done`).
    /// Runs on the actor outside Lua execution; may free `request` and must not `call`.
    ended: ?*const fn (request: *Request) void = null,
    next: ?*Request = null,

    const Phase = enum { queued, running, waiting, awaiting, resuming, canceling, draining, tearing_down, done };

    /// Returns the first line of `failure`.
    pub fn message(self: *const Request) ?[]const u8 {
        const failure = self.failure orelse return null;
        return mem.sliceTo(failure, '\n');
    }

    /// Returns the root request of this request's task tree.
    pub fn root(self: *Request) *Request {
        var cur = self;
        while (cur.parent) |p| cur = p;
        return cur;
    }

    /// Returns whether this request's cancel or abort latch is set.
    pub fn isCanceled(self: *const Request) bool {
        if (self.cancel.isSet()) return true;
        if (self.abort) |latch| return latch.isSet();
        return false;
    }

    /// Returns whether this request is a canceled task.
    pub fn isCanceledTask(self: *const Request) bool {
        return (self.is_task or self.parent != null) and self.isCanceled();
    }

    /// Returns whether this request has reached its terminal state.
    pub fn isDone(self: *const Request) bool {
        return self.phase == .done;
    }

    /// Returns whether `self` is a strict descendant of `ancestor`.
    pub fn isDescendantOf(self: *const Request, ancestor: *const Request) bool {
        var cur = self.parent;
        while (cur) |p| : (cur = p.parent) {
            if (p == ancestor) return true;
        }
        return false;
    }
};

/// State for a request yielded waiting on one or more sibling/child requests.
pub const AwaitState = struct {
    waiter: *Request = undefined,
    targets: []const *Request,
    winner: ?*Request = null,
    ignore_cancel: bool = false,
    on_cancel: Latch.Listener = .{},
    on_abort: Latch.Listener = .{},
    listened_cancel: bool = false,
    listened_abort: bool = false,
    next: ?*AwaitState = null,
    prev: ?*AwaitState = null,
};

/// Background work awaited by a yielded Lua request.
pub const Wait = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, io: Io) void,
    /// Optional cleanup run on the actor thread if canceled before `run` starts.
    cancel_queued: ?*const fn (ctx: *anyopaque) void = null,
    actor: *LuaActor = undefined,
    k: c.lua_KFunction = null,
    k_ctx: c.lua_KContext = 0,
    queued_canceled: bool = false,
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
        .next_root_id = 1,
        .awaiting_head = null,
        .roots_head = null,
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
        self.wake();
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

/// Returns the root request of the currently running Lua request, or null.
pub fn root(self: *const LuaActor) ?*Request {
    const request = self.running orelse return null;
    return request.root();
}

/// Spawns `child` owned by the currently running `parent` request on the actor
/// thread. `child` inherits `parent`'s root tree and must have `ended` set.
pub fn spawnChild(self: *LuaActor, parent: *Request, child: *Request) error{TooManyTasks}!void {
    assert(self.running == parent);
    assert(child.phase == .queued);
    assert(child.ended != null);
    const root_req = parent.root();
    if (root_req.live_tasks >= max_live_tasks) return error.TooManyTasks;
    root_req.live_tasks += 1;
    child.parent = parent;
    child.root_id = root_req.root_id;
    child.sibling = parent.children;
    parent.children = child;
    self.inbox.put(self.io, child);
}

/// Spawns `child` owned by `parent` and yields `parent` for one actor turn so
/// `child` runs eagerly up to its first yield before `parent` resumes in `k`.
pub fn spawnChildAndYield(
    self: *LuaActor,
    state: State,
    parent: *Request,
    child: *Request,
    k: c.lua_KFunction,
    context: c.lua_KContext,
) error{TooManyTasks}!c_int {
    try self.spawnChild(parent, child);
    parent.phase = .resuming;
    self.inbox.put(self.io, parent);
    return lua.Vm.yieldToWait(state, k, context);
}

/// Sets `request.cancel` and wakes any canceled `.awaiting` or queued-wait requests.
/// Must be called on the actor thread.
pub fn cancelRequest(self: *LuaActor, request: *Request) void {
    if (request.phase == .done) return;
    const root_req = request.root();
    request.cancel.set(self.io);
    self.wakeCanceledAwaiting();
    self.cancelQueuedWaits(root_req);
}

/// Yields the current request thread until any request in `aw.targets` reaches
/// `.done`, or until the caller itself is canceled (unless `aw.ignore_cancel`).
/// Resumes in `k` with `context`.
pub fn awaitTasks(
    self: *LuaActor,
    state: State,
    aw: *AwaitState,
    k: c.lua_KFunction,
    context: c.lua_KContext,
) c_int {
    const request = self.running orelse lua.raise(state, "cannot wait outside a request", .{});
    if (!self.vm.canWait(state, request.thread)) lua.raise(state, "cannot wait here", .{});
    assert(request.wait == null);
    assert(request.async_wait == null);
    assert(aw.targets.len > 0);
    if (!aw.ignore_cancel and request.isCanceled()) {
        self.vm.raiseIfStopped(state);
    }
    for (aw.targets) |target| {
        if (target.phase == .done) {
            aw.winner = target;
            if (k) |cont| return cont(state, c.LUA_OK, context);
            return 0;
        }
    }
    aw.waiter = request;
    aw.winner = null;
    request.async_wait = aw;
    request.phase = .awaiting;
    self.linkAwait(aw);
    return lua.Vm.yieldToWait(state, k, context);
}

/// Returns whether the currently running Lua state can yield via `wait`.
pub fn canWait(self: *const LuaActor, state: State) bool {
    const request = self.running orelse return false;
    return self.vm.canWait(state, request.thread);
}

/// Spawns `work` on a background task (or queues it FIFO when the root request
/// already has `max_concurrent_waits` active waits) and yields the current
/// request thread, resuming in `k` with `context` once `work` finishes.
/// Invokes `work.cancel_queued` and raises a Lua error if the wait cannot start.
pub fn wait(self: *LuaActor, state: State, work: *Wait, k: c.lua_KFunction, context: c.lua_KContext) c_int {
    const request = self.running orelse {
        if (work.cancel_queued) |cb| cb(work.ctx);
        lua.raise(state, "cannot wait outside a request", .{});
    };
    if (!self.vm.canWait(state, request.thread)) {
        if (work.cancel_queued) |cb| cb(work.ctx);
        lua.raise(state, "cannot wait here", .{});
    }
    if (request.isCanceledTask()) {
        if (work.cancel_queued) |cb| cb(work.ctx);
        self.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    assert(request.wait == null);
    assert(request.async_wait == null);
    work.actor = self;
    work.k = k;
    work.k_ctx = context;
    work.queued_canceled = false;
    const root_req = request.root();
    request.wait = work;
    request.phase = .waiting;
    if (root_req.active_waits < max_concurrent_waits) {
        root_req.active_waits += 1;
        request.wait_started = true;
        work.future = self.io.concurrent(runWait, .{ self, request, work }) catch {
            root_req.active_waits -= 1;
            request.wait_started = false;
            request.wait = null;
            request.phase = .running;
            if (work.cancel_queued) |cb| cb(work.ctx);
            lua.raise(state, "cannot wait: no task is free", .{});
        };
    } else {
        request.wait_started = false;
        assert(request.wait_next == null);
        if (root_req.queued_waits_tail) |tail| {
            tail.wait_next = request;
        } else {
            root_req.queued_waits_head = request;
        }
        root_req.queued_waits_tail = request;
    }
    return lua.Vm.yieldToWait(state, afterWaitTrampoline, @intCast(@intFromPtr(work)));
}

fn afterWaitTrampoline(state_or_null: ?State, status: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const work: *Wait = @ptrFromInt(@as(usize, @intCast(context)));
    const self = work.actor;
    const request = self.running orelse unreachable;
    if (work.queued_canceled) {
        self.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    const results = if (work.k) |cont| cont(state, status, work.k_ctx) else 0;
    if (request.isCanceledTask()) {
        self.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    return results;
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
                .waiting => self.proceedWait(request),
                .resuming => self.proceedResume(request),
                .canceling => self.proceedCancelQueued(request),
                .tearing_down => self.finishTeardown(request),
                .running, .awaiting, .draining, .done => unreachable,
            },
            .drain => {
                self.wakeCanceledAwaiting();
                self.cancelAllQueuedWaits();
            },
            .timeout, .woken => {
                self.wakeCanceledAwaiting();
                self.cancelAllQueuedWaits();
                if (self.timers) |timers| timers.tick(timers.ctx);
            },
            .closed => break,
        }
    }
    assert(self.active == 0);
}

/// Unbounded FIFO queue so background wait tasks can re-enqueue without deadlocking.
const Inbox = struct {
    state: Locked(QueueState) = .init(.{}),

    const QueueState = struct {
        first: ?*Request = null,
        last: ?*Request = null,
        woken: bool = false,
        closed: bool = false,
    };

    const Take = union(enum) {
        request: *Request,
        timeout,
        woken,
        drain,
        closed,
    };

    /// After `close`, only in-flight or child requests of active work may be enqueued.
    fn put(self: *Inbox, io: Io, request: *Request) void {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        const q = guard.value;
        if (q.closed) {
            assert(request.phase != .queued or request.parent != null);
        }
        assert(request.next == null);
        if (q.last) |last| {
            last.next = request;
        } else {
            q.first = request;
        }
        q.last = request;
        guard.signal(io);
    }

    fn wake(self: *Inbox, io: Io) void {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        guard.value.woken = true;
        guard.signal(io);
    }

    /// Returns the next request, a timer/wake notification, or `.closed` once
    /// closed with no `active` requests remaining.
    fn take(self: *Inbox, io: Io, active: u32, deadline: ?Io.Timestamp) Take {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        const q = guard.value;
        while (true) {
            if (q.first) |request| {
                q.first = request.next;
                if (q.first == null) q.last = null;
                request.next = null;
                return .{ .request = request };
            }
            if (q.closed and active == 0) return .closed;
            if (q.woken) {
                q.woken = false;
                return if (q.closed) .drain else .woken;
            }
            if (q.closed) {
                guard.waitUncancelable(io);
                continue;
            }
            if (deadline) |at| {
                if (Io.Timestamp.now(io, .awake).nanoseconds >= at.nanoseconds) return .timeout;
                const prev = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(prev);
                const timeout: Io.Timeout = .{ .deadline = .{ .raw = at, .clock = .awake } };
                guard.waitTimeout(io, timeout) catch |err| switch (err) {
                    error.Timeout => {
                        if (q.closed) continue;
                        return .timeout;
                    },
                    error.Canceled => unreachable,
                };
            } else {
                guard.waitUncancelable(io);
            }
        }
    }

    fn close(self: *Inbox, io: Io) void {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        guard.value.closed = true;
        guard.value.woken = true;
        guard.signal(io);
    }
};

fn wakeFromLatch(ctx: *anyopaque, io: Io) void {
    const self: *LuaActor = @ptrCast(@alignCast(ctx));
    self.inbox.wake(io);
}

fn linkRoot(self: *LuaActor, request: *Request) void {
    assert(!request.linked_root);
    request.root_prev = null;
    request.root_next = self.roots_head;
    if (self.roots_head) |head| head.root_prev = request;
    self.roots_head = request;
    request.linked_root = true;
}

fn unlinkRoot(self: *LuaActor, request: *Request) void {
    if (!request.linked_root) return;
    if (request.root_prev) |prev| {
        prev.root_next = request.root_next;
    } else {
        assert(self.roots_head == request);
        self.roots_head = request.root_next;
    }
    if (request.root_next) |next| next.root_prev = request.root_prev;
    request.root_prev = null;
    request.root_next = null;
    request.linked_root = false;
}

fn linkAwait(self: *LuaActor, aw: *AwaitState) void {
    assert(aw.prev == null);
    assert(aw.next == null);
    aw.next = self.awaiting_head;
    if (self.awaiting_head) |head| head.prev = aw;
    self.awaiting_head = aw;
    if (!aw.ignore_cancel) {
        aw.on_cancel = .{ .callback = .{ .ctx = self, .call = wakeFromLatch } };
        aw.waiter.cancel.listen(self.io, &aw.on_cancel);
        aw.listened_cancel = true;
        if (aw.waiter.abort) |abort| {
            aw.on_abort = .{ .callback = .{ .ctx = self, .call = wakeFromLatch } };
            abort.listen(self.io, &aw.on_abort);
            aw.listened_abort = true;
        }
    }
}

fn unlinkAwait(self: *LuaActor, aw: *AwaitState) void {
    if (aw.listened_abort) {
        if (aw.waiter.abort) |abort| abort.unlisten(self.io, &aw.on_abort);
        aw.listened_abort = false;
    }
    if (aw.listened_cancel) {
        aw.waiter.cancel.unlisten(self.io, &aw.on_cancel);
        aw.listened_cancel = false;
    }
    if (aw.prev) |prev| {
        prev.next = aw.next;
    } else {
        assert(self.awaiting_head == aw);
        self.awaiting_head = aw.next;
    }
    if (aw.next) |next| next.prev = aw.prev;
    aw.prev = null;
    aw.next = null;
}

fn wakeAwaitingFor(self: *LuaActor, target: *Request) void {
    var cur = self.awaiting_head;
    while (cur) |aw| {
        cur = aw.next;
        for (aw.targets) |wanted| {
            if (wanted == target) {
                aw.winner = target;
                target.awaited = true;
                self.unlinkAwait(aw);
                aw.waiter.async_wait = null;
                aw.waiter.phase = .resuming;
                self.inbox.put(self.io, aw.waiter);
                break;
            }
        }
    }
}

fn wakeCanceledAwaiting(self: *LuaActor) void {
    var cur = self.awaiting_head;
    while (cur) |aw| {
        cur = aw.next;
        if (aw.ignore_cancel) continue;
        if (aw.waiter.isCanceled()) {
            aw.winner = null;
            self.unlinkAwait(aw);
            aw.waiter.async_wait = null;
            aw.waiter.phase = .resuming;
            self.inbox.put(self.io, aw.waiter);
        }
    }
}

fn cancelAllQueuedWaits(self: *LuaActor) void {
    var cur = self.roots_head;
    while (cur) |root_req| : (cur = root_req.root_next) {
        if (root_req.queued_waits_head != null) self.cancelQueuedWaits(root_req);
    }
}

fn cancelQueuedWaits(self: *LuaActor, root_req: *Request) void {
    var prev: ?*Request = null;
    var cur = root_req.queued_waits_head;
    while (cur) |req| {
        const next = req.wait_next;
        if (req.isCanceledTask()) {
            if (prev) |p| {
                p.wait_next = next;
            } else {
                root_req.queued_waits_head = next;
            }
            if (next == null) root_req.queued_waits_tail = prev;
            req.wait_next = null;
            req.phase = .canceling;
            self.inbox.put(self.io, req);
        } else {
            prev = req;
        }
        cur = next;
    }
}

fn proceedCancelQueued(self: *LuaActor, request: *Request) void {
    assert(self.running == null);
    const work = request.wait orelse unreachable;
    request.wait = null;
    if (work.cancel_queued) |cb| cb(work.ctx);
    work.queued_canceled = true;
    request.phase = .running;
    self.proceedWith(request, 0);
}

fn dispatchQueuedWaits(self: *LuaActor, root_req: *Request) void {
    while (root_req.active_waits < max_concurrent_waits) {
        const next_req = root_req.queued_waits_head orelse return;
        root_req.queued_waits_head = next_req.wait_next;
        if (root_req.queued_waits_head == null) root_req.queued_waits_tail = null;
        next_req.wait_next = null;
        if (next_req.isCanceledTask()) {
            next_req.phase = .canceling;
            self.inbox.put(self.io, next_req);
            continue;
        }
        const next_work = next_req.wait orelse unreachable;
        root_req.active_waits += 1;
        next_req.wait_started = true;
        next_work.future = self.io.concurrent(runWait, .{ self, next_req, next_work }) catch {
            root_req.active_waits -= 1;
            next_req.wait_started = false;
            next_req.wait = null;
            if (next_work.cancel_queued) |cb| cb(next_work.ctx);
            self.finishLua(next_req, "cannot wait: no task is free");
            continue;
        };
    }
}

fn begin(self: *LuaActor, request: *Request) void {
    if (request.parent == null) {
        request.root_id = self.next_root_id;
        self.next_root_id += 1;
    }
    if (request.cancel.isSet()) {
        request.stopped = .interrupted;
        return self.finishLua(request, if (request.is_task or request.parent != null) "canceled" else "interrupted");
    }
    request.thread = self.vm.newThread() catch return self.fail(request);
    request.has_thread = true;
    request.counted_active = true;
    self.active += 1;
    if (request.parent == null) self.linkRoot(request);
    request.phase = .running;
    c.lua_pushcclosure(request.thread.state, requestMain, 0);
    c.lua_pushlightuserdata(request.thread.state, request);
    self.proceedWith(request, 1);
}

fn proceedWait(self: *LuaActor, request: *Request) void {
    const work = request.wait orelse unreachable;
    request.wait = null;
    assert(request.wait_started);
    request.wait_started = false;
    work.future.await(self.io);
    const root_req = request.root();
    assert(root_req.active_waits > 0);
    root_req.active_waits -= 1;
    self.dispatchQueuedWaits(root_req);
    request.phase = .running;
    self.proceedWith(request, 0);
}

fn proceedResume(self: *LuaActor, request: *Request) void {
    request.phase = .running;
    self.proceedWith(request, 0);
}

fn proceedWith(self: *LuaActor, request: *Request, args: c_int) void {
    assert(request.phase == .running);
    assert(self.running == null);
    self.running = request;
    if (request.root().is_task) request.used = .zero;
    if (request.memory) |*memory| request.arena = memory.rotate();
    const started: Io.Timestamp = .now(self.io, .awake);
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
        .finished => self.finishLua(request, null),
        .yielded => switch (request.phase) {
            .waiting, .awaiting, .resuming => {},
            else => self.finishLua(request, "Lua code yielded outside a coroutine"),
        },
    }
}

fn fail(self: *LuaActor, request: *Request) void {
    const failure = self.vm.takeError();
    self.finishLua(request, request.arena.dupe(u8, failure) catch "out of memory");
}

fn finishLua(self: *LuaActor, request: *Request, failure: ?[]const u8) void {
    if (request.has_thread) {
        self.vm.release(request.thread);
        request.has_thread = false;
    }
    request.pending_failure = failure;
    self.advanceFinish(request);
}

fn cancelChildren(self: *LuaActor, parent: *Request) void {
    const root_req = parent.root();
    var child = parent.children;
    while (child) |cur| : (child = cur.sibling) {
        cur.cancel.set(self.io);
    }
    self.wakeCanceledAwaiting();
    self.cancelQueuedWaits(root_req);
}

fn advanceFinish(self: *LuaActor, request: *Request) void {
    if (request.children != null) {
        request.phase = .draining;
        self.cancelChildren(request);
        return;
    }
    if (request.teardown) |teardown_fn| {
        request.teardown = null;
        request.phase = .tearing_down;
        request.teardown_future = self.io.concurrent(runTeardown, .{ self, request, teardown_fn }) catch {
            teardown_fn(request.ctx, self.io);
            self.end(request, request.pending_failure);
            return;
        };
        return;
    }
    self.end(request, request.pending_failure);
}

fn runTeardown(
    self: *LuaActor,
    request: *Request,
    teardown_fn: *const fn (ctx: *anyopaque, io: Io) void,
) void {
    teardown_fn(request.ctx, self.io);
    self.inbox.put(self.io, request);
}

fn finishTeardown(self: *LuaActor, request: *Request) void {
    request.teardown_future.await(self.io);
    self.end(request, request.pending_failure);
}

fn unlinkChild(parent: *Request, child: *Request) void {
    var slot: *?*Request = &parent.children;
    while (slot.*) |cur| {
        if (cur == child) {
            slot.* = cur.sibling;
            child.sibling = null;
            return;
        }
        slot = &cur.sibling;
    }
    unreachable;
}

fn end(self: *LuaActor, request: *Request, failure: ?[]const u8) void {
    self.unlinkRoot(request);
    if (request.counted_active) {
        assert(self.active > 0);
        self.active -= 1;
        request.counted_active = false;
    }
    const maybe_parent = request.parent;
    if (maybe_parent) |parent| {
        const root_req = parent.root();
        assert(root_req.live_tasks > 0);
        root_req.live_tasks -= 1;
        unlinkChild(parent, request);
        request.parent = null;
    }
    if (request.cleanup) |cleanup| cleanup(request.ctx);
    request.failure = failure;
    request.phase = .done;
    self.wakeAwaitingFor(request);
    if (request.ended) |ended| {
        ended(request);
    } else {
        request.done.set(self.io);
    }
    if (maybe_parent) |parent| {
        if (parent.phase == .draining and parent.children == null) {
            self.advanceFinish(parent);
        }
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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

test "a wait inside nested coroutines lets other requests run and keeps the values they yield" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var nested: Script = .{ .source =
            \\local co = coroutine.create(function(first)
            \\  local got = coroutine.wrap(function() return pause() end)()
            \\  local sent = coroutine.yield(first + got)
            \\  return sent * 2, "end"
            \\end)
            \\local ok, sum = coroutine.resume(co, 10)
            \\assert(ok and sum == 17 and coroutine.status(co) == "suspended")
            \\local done, twice, last = coroutine.resume(co, 4)
            \\assert(done and twice == 8 and last == "end" and coroutine.status(co) == "dead")
            \\return sum + twice
        };
        t.post(&nested);
        t.pause.started.waitUncancelable(io);

        var other: Script = .{ .source = "return 2" };
        t.run(&other);
        try testing.expectEqual(2, other.result.?);
        try testing.expect(!nested.finished.isSet());

        t.pause.gate.set(io);
        nested.finished.waitUncancelable(io);
        try testing.expectEqual(null, nested.request.failure);
        try testing.expectEqual(25, nested.result.?);
    }
}

test "other Lua code cannot resume or close a coroutine that waits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var waiting: Script = .{ .source =
            \\shared = coroutine.create(function() return pause() end)
            \\local ok, got = coroutine.resume(shared)
            \\assert(ok and coroutine.status(shared) == "dead" and coroutine.close(shared))
            \\return got
        };
        t.post(&waiting);
        t.pause.started.waitUncancelable(io);

        var other: Script = .{ .source =
            \\assert(coroutine.status(shared) == "normal")
            \\local ok, err = coroutine.resume(shared)
            \\assert(not ok and err == "cannot resume non-suspended coroutine", err)
            \\ok, err = pcall(coroutine.close, shared)
            \\assert(not ok and err:find("cannot close a normal coroutine", 1, true), err)
            \\return 2
        };
        t.run(&other);
        try testing.expectEqual(null, other.request.failure);

        t.pause.gate.set(io);
        waiting.finished.waitUncancelable(io);
        try testing.expectEqual(null, waiting.request.failure);
        try testing.expectEqual(7, waiting.result.?);
    }
}

test "a cancel ends a wait inside nested coroutines, even if Lua code catches the error" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var waiting: Script = .{ .source =
            \\closed, continued = 0, 0
            \\coroutine.wrap(function()
            \\  local inner = coroutine.wrap(function()
            \\    local guard <close> = setmetatable({}, { __close = function() closed = 1 end })
            \\    pcall(pause)
            \\    continued = 1
            \\  end)
            \\  pcall(inner)
            \\  continued = 1
            \\end)()
            \\continued = 1
        };
        waiting.request.is_task = true;
        t.post(&waiting);
        t.pause.started.waitUncancelable(io);
        waiting.request.cancel.set(io);
        t.pause.gate.set(io);
        waiting.finished.waitUncancelable(io);
        try testing.expect(mem.find(u8, waiting.request.message().?, "interrupted") != null);

        var after: Script = .{ .source = "return closed * 10 + continued" };
        t.run(&after);
        try testing.expectEqual(null, after.request.failure);
        try testing.expectEqual(10, after.result.?);
    }
}

test "coroutines report errors and misuse as in plain Lua" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var script: Script = .{ .source =
            \\local closed = false
            \\local wrapped = coroutine.wrap(function()
            \\  local guard <close> = setmetatable({}, { __close = function() closed = true end })
            \\  error("deep")
            \\end)
            \\local ok, err = pcall(wrapped)
            \\assert(not ok and closed and err == "test:4: deep", err)
            \\ok, err = pcall(function() wrapped() end)
            \\assert(not ok and err:find("cannot resume dead coroutine", 1, true), err)
            \\ok, err = coroutine.resume(coroutine.running())
            \\assert(not ok and err == "cannot resume non-suspended coroutine", err)
            \\ok, err = pcall(coroutine.resume, 1)
            \\assert(not ok and err:find("bad argument #1", 1, true), err)
            \\ok, err = pcall(coroutine.status, 1)
            \\assert(not ok and err:find("bad argument #1 to 'status'", 1, true), err)
            \\ok, err = pcall(coroutine.wrap, 1)
            \\assert(not ok and err:find("bad argument #1", 1, true), err)
            \\ok, err = coroutine.resume(coroutine.create(function() error({ code = 5 }) end))
            \\assert(not ok)
            \\return err.code
        };
        t.run(&script);
        try testing.expectEqual(null, script.request.failure);
        try testing.expectEqual(5, script.result.?);
    }
}

test "Lua code cannot wait below a function that cannot yield, or yield to jig" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var nested: Script = .{ .source =
            \\table.sort({ 2, 1 }, function() return coroutine.wrap(function() return pause() end)() end)
        };
        t.run(&nested);
        try testing.expect(mem.find(u8, nested.request.message().?, "cannot wait here") != null);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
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

test "LuaActor drains unfinished child tasks on normal exit, error, and cancel" {
    const Child = struct {
        const Self = @This();
        io: Io,
        started: Io.Event = .unset,
        aborted: std.atomic.Value(bool) = .init(false),
        ended_flag: std.atomic.Value(bool) = .init(false),
        parent_cancel: *const Latch = undefined,
        on_parent: Latch.Listener = .{},
        wait_work: Wait = undefined,
        request: Request = .{
            .kind = .task,
            .ctx = undefined,
            .start = start,
            .finish = finish,
            .ended = ended,
            .arena = undefined,
        },

        fn start(_: *anyopaque, _: State) ?u16 {
            return null;
        }

        fn finish(_: *anyopaque, _: State, _: c_int) void {}

        fn ended(req: *Request) void {
            const self: *Self = @fieldParentPtr("request", req);
            self.parent_cancel.unlisten(self.io, &self.on_parent);
            self.ended_flag.store(true, .release);
        }

        fn runWait(ctx: *anyopaque, io: Io) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.started.set(io);
            var ev: Io.Event = .unset;
            var l: Latch.Listener = .{ .event = &ev };
            self.request.cancel.listen(io, &l);
            defer self.request.cancel.unlisten(io, &l);
            ev.waitTimeout(io, .{ .duration = .{
                .raw = .fromSeconds(10),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            if (self.request.cancel.isSet()) self.aborted.store(true, .release);
        }
    };
    const Spawner = struct {
        const Self = @This();
        actor: *LuaActor,
        arena: Allocator,
        child: *Child,

        fn spawnFn(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const parent = self.actor.running.?;
            self.child.request.ctx = self.child;
            self.child.request.arena = self.arena;
            self.child.request.start = childStart;
            self.child.parent_cancel = &parent.cancel;
            self.child.on_parent = .{ .latch = &self.child.request.cancel };
            parent.cancel.listen(self.actor.io, &self.child.on_parent);
            self.child.wait_work = .{ .ctx = self.child, .run = Child.runWait };
            self.child.request.ended = Child.ended;
            return self.actor.spawnChildAndYield(state, parent, &self.child.request, doneSpawn, 0) catch unreachable;
        }

        fn doneSpawn(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 0;
        }

        fn childStart(ctx: *anyopaque, state: State) ?u16 {
            const child: *Child = @ptrCast(@alignCast(ctx));
            _ = c.lua_getglobal(state, "_child_wait");
            c.lua_pushlightuserdata(state, child);
            return 1;
        }

        fn childWait(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const child: *Child = @ptrCast(@alignCast(c.lua_touserdata(state, 1).?));
            return self.actor.wait(state, &child.wait_work, childResumed, 0);
        }

        fn childResumed(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 0;
        }
    };

    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        inline for (.{ "spawn_child(); return 1", "spawn_child(); error('boom')" }) |src| {
            var child: Child = .{ .io = io };
            var spawner: Spawner = .{
                .actor = &t.actor,
                .arena = t.arena_state.allocator(),
                .child = &child,
            };
            c.lua_pushlightuserdata(t.vm.state, &spawner);
            c.lua_pushcclosure(t.vm.state, Spawner.spawnFn, 1);
            c.lua_setglobal(t.vm.state, "spawn_child");
            c.lua_pushlightuserdata(t.vm.state, &spawner);
            c.lua_pushcclosure(t.vm.state, Spawner.childWait, 1);
            c.lua_setglobal(t.vm.state, "_child_wait");

            var script: Script = .{ .source = src };
            t.run(&script);
            try testing.expect(child.started.isSet());
            try testing.expect(child.aborted.load(.acquire));
            try testing.expect(child.ended_flag.load(.acquire));
            try testing.expect(child.request.isDone());
        }
    }
}

test "LuaActor caps concurrent waits at 16 per root and queues excess waits FIFO" {
    const Worker = struct {
        const Self = @This();
        io: Io,
        in_flight: *std.atomic.Value(u32),
        peak: *std.atomic.Value(u32),
        completed: *std.atomic.Value(u32),
        wait_work: Wait = undefined,
        request: Request = .{
            .kind = .task,
            .ctx = undefined,
            .start = start,
            .finish = finish,
            .ended = ended,
            .arena = undefined,
        },

        fn start(ctx: *anyopaque, state: State) ?u16 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = c.lua_getglobal(state, "_worker_wait");
            c.lua_pushlightuserdata(state, self);
            return 1;
        }

        fn finish(_: *anyopaque, _: State, _: c_int) void {}
        fn ended(_: *Request) void {}

        fn run(ctx: *anyopaque, io: Io) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const cur = self.in_flight.fetchAdd(1, .acq_rel) + 1;
            var prev = self.peak.load(.acquire);
            while (cur > prev) {
                if (self.peak.cmpxchgWeak(prev, cur, .acq_rel, .acquire)) |actual| {
                    prev = actual;
                } else break;
            }
            io.sleep(.fromMilliseconds(10), .awake) catch {}; // ziglint-ignore: Z026 -- sim sleep
            _ = self.in_flight.fetchSub(1, .acq_rel);
            _ = self.completed.fetchAdd(1, .acq_rel);
        }
    };
    const Harness = struct {
        const Self = @This();
        actor: *LuaActor,
        arena: Allocator,
        workers: []Worker,
        next_idx: usize = 0,

        fn spawnAll(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const parent = self.actor.running.?;
            const idx = self.next_idx;
            self.next_idx += 1;
            const w = &self.workers[idx];
            w.request.ctx = w;
            w.request.arena = self.arena;
            w.wait_work = .{ .ctx = w, .run = Worker.run };
            return self.actor.spawnChildAndYield(state, parent, &w.request, afterSpawn, 0) catch unreachable;
        }

        fn afterSpawn(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 0;
        }

        fn workerWait(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const w: *Worker = @ptrCast(@alignCast(c.lua_touserdata(state, 1).?));
            return self.actor.wait(state, &w.wait_work, afterWait, 0);
        }

        fn afterWait(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 0;
        }

        fn waitAll(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const idx: usize = @intCast(c.lua_tointegerx(state, 1, null));
            const aw = self.arena.create(AwaitState) catch unreachable;
            const targets = self.arena.alloc(*Request, 1) catch unreachable;
            targets[0] = &self.workers[idx].request;
            aw.* = .{ .targets = targets };
            return self.actor.awaitTasks(state, aw, afterWait, 0);
        }
    };

    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var in_flight: std.atomic.Value(u32) = .init(0);
        var peak: std.atomic.Value(u32) = .init(0);
        var completed: std.atomic.Value(u32) = .init(0);
        var workers: [20]Worker = undefined;
        for (&workers) |*w| {
            w.* = .{
                .io = io,
                .in_flight = &in_flight,
                .peak = &peak,
                .completed = &completed,
            };
        }
        var harness: Harness = .{
            .actor = &t.actor,
            .arena = t.arena_state.allocator(),
            .workers = &workers,
        };
        c.lua_pushlightuserdata(t.vm.state, &harness);
        c.lua_pushcclosure(t.vm.state, Harness.spawnAll, 1);
        c.lua_setglobal(t.vm.state, "spawn_one");
        c.lua_pushlightuserdata(t.vm.state, &harness);
        c.lua_pushcclosure(t.vm.state, Harness.workerWait, 1);
        c.lua_setglobal(t.vm.state, "_worker_wait");
        c.lua_pushlightuserdata(t.vm.state, &harness);
        c.lua_pushcclosure(t.vm.state, Harness.waitAll, 1);
        c.lua_setglobal(t.vm.state, "wait_one");

        var script: Script = .{
            .source =
            \\for i = 0, 19 do spawn_one() end
            \\for i = 0, 19 do wait_one(i) end
            \\return 20
            ,
        };
        t.run(&script);
        try testing.expectEqual(null, script.request.failure);
        try testing.expectEqual(20, script.result.?);
        try testing.expectEqual(20, completed.load(.acquire));
        try testing.expectEqual(max_concurrent_waits, peak.load(.acquire));
    }
}

test "LuaActor runs child background teardown without deadlocking the actor" {
    const TeardownChild = struct {
        const Self = @This();
        actor: *LuaActor,
        arena: Allocator,
        teardown_ran: std.atomic.Value(bool) = .init(false),
        nested_result: ?i64 = null,
        request: Request = .{
            .kind = .task,
            .ctx = undefined,
            .start = start,
            .finish = finish,
            .teardown = teardownFn,
            .ended = ended,
            .arena = undefined,
        },

        fn start(_: *anyopaque, state: State) ?u16 {
            if (c.luaL_loadbufferx(state, "return 1", 8, "=child", "t") != c.LUA_OK) _ = c.lua_error(state);
            return 0;
        }

        fn finish(_: *anyopaque, _: State, _: c_int) void {}
        fn ended(_: *Request) void {}

        fn teardownFn(ctx: *anyopaque, _: Io) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            var nested: Script = .{ .source = "return 99" };
            nested.io = self.actor.io;
            nested.request.ctx = &nested;
            nested.request.arena = self.arena;
            self.actor.call(&nested.request);
            self.nested_result = nested.result;
            self.teardown_ran.store(true, .release);
        }
    };
    const Spawner = struct {
        const Self = @This();
        child: *TeardownChild,

        fn spawn(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            const parent = self.child.actor.running.?;
            self.child.request.ctx = self.child;
            self.child.request.arena = self.child.arena;
            return self.child.actor.spawnChildAndYield(
                state,
                parent,
                &self.child.request,
                done,
                0,
            ) catch unreachable;
        }

        fn done(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 0;
        }
    };

    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        defer t.deinit();

        var child: TeardownChild = .{ .actor = &t.actor, .arena = t.arena_state.allocator() };
        var spawner: Spawner = .{ .child = &child };
        c.lua_pushlightuserdata(t.vm.state, &spawner);
        c.lua_pushcclosure(t.vm.state, Spawner.spawn, 1);
        c.lua_setglobal(t.vm.state, "spawn_teardown");

        var script: Script = .{ .source = "spawn_teardown(); return 5" };
        t.run(&script);
        try testing.expectEqual(null, script.request.failure);
        try testing.expectEqual(5, script.result.?);
        try testing.expect(child.teardown_ran.load(.acquire));
        try testing.expectEqual(99, child.nested_result.?);
    }
}

test "LuaActor deinit drains a posted request that is awaiting when canceled after inbox close" {
    const AwaitTarget = struct {
        const Self = @This();
        actor: *LuaActor,
        io: Io,
        started: Io.Event = .unset,
        target: Request = .{
            .kind = .task,
            .ctx = undefined,
            .start = undefined,
            .finish = undefined,
            .arena = undefined,
            .phase = .running,
        },
        targets: [1]*Request = undefined,
        aw: AwaitState = .{ .targets = &.{} },

        fn awaitFn(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            self.targets = .{&self.target};
            self.aw = .{ .targets = &self.targets };
            self.started.set(self.io);
            return self.actor.awaitTasks(state, &self.aw, afterAwait, @intCast(@intFromPtr(self)));
        }

        fn afterAwait(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
            const state = state_or_null orelse return 0;
            const self: *Self = @ptrFromInt(@as(usize, @intCast(context)));
            if (self.aw.winner == null) self.actor.vm.raiseIfStopped(state);
            return 0;
        }
    };

    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestActor = undefined;
        try t.init(io);
        var target: AwaitTarget = .{ .actor = &t.actor, .io = io };
        c.lua_pushlightuserdata(t.vm.state, &target);
        c.lua_pushcclosure(t.vm.state, AwaitTarget.awaitFn, 1);
        c.lua_setglobal(t.vm.state, "await_forever");

        var posted: Script = .{ .source = "await_forever()" };
        t.post(&posted);
        target.started.waitUncancelable(io);
        var ping: Script = .{ .source = "return 1" };
        t.run(&ping);
        try testing.expectEqual(1, ping.result.?);

        t.actor.inbox.close(io);
        posted.request.cancel.set(io);
        t.actor.deinit();
        defer {
            t.vm.destroy();
            t.arena_state.deinit();
        }
        try testing.expect(posted.finished.isSet());
        try testing.expectEqualStrings("interrupted", posted.request.message().?);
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

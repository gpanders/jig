//! Tool calls that run on another task while their caller receives the values
//! that the tool passes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const results = @import("../protocol/result.zig");
const staged = @import("staged.zig");
const tools = @import("tools.zig");

/// A call that passes JSON values.
pub const JsonCall = Watched([]const u8, []const u8);

/// A call of a staged tool, which passes updates.
pub const StagedCall = Watched(staged.Update, results.Result);

/// The stages that a call runs.
pub const Stages = union(enum) {
    all,
    /// One stage, from a JSON state or from the start.
    one: ?[]const u8,
};

fn Watched(comptime Value: type, comptime Reply: type) type {
    return struct {
        const Self = @This();

        /// The answer of the caller to a value.
        pub const Answer = union(enum) {
            more,
            /// End the call with this reply as its result.
            done: Reply,
            aborted,
        };

        id: u32,
        gpa: Allocator,
        io: Io,
        /// Owns the request and the result. Only the task of the call uses it.
        arena_state: std.heap.ArenaAllocator,
        /// Memory for the caller. The caller can reset it between steps.
        caller_arena: std.heap.ArenaAllocator,
        request: Request,
        ctx: tools.Context,
        abort: Latch = .{},
        on_parent: Latch.Listener = .{},
        parent: *Latch,
        state: Locked(State) = .init(.{}),
        /// Set when `State` changes for the caller.
        wake: Io.Event = .unset,
        /// Set when `State` changes for the tool.
        answered: Io.Event = .unset,
        task: Io.Future(void),
        /// Receives the updates of a staged tool.
        receiver: staged.Receiver = undefined,

        const State = struct {
            /// The value that the tool passed. Valid until the answer.
            value: ?Value = null,
            /// Whether the caller received `value`.
            received: bool = false,
            answer: ?Answer = null,
            /// The reply of a `done` answer, owned by `gpa`.
            reply: ?Reply = null,
            result: ?tools.Result = null,
            /// Whether the caller will not ask for the next step again.
            released: bool = false,
            /// Whether a caller task is inside `next` and still holds listeners on `self`.
            in_next: bool = false,
        };

        pub const Request = struct {
            /// Identifies the call in its list. The caller picks a unique number.
            id: u32 = 0,
            call_id: []const u8 = "",
            name: []const u8,
            args_json: []const u8,
            /// Whether the caller receives the values of the call.
            passes: bool = true,
            stages: Stages = .all,
            /// The tool that `name` identifies, when `execute` needs it.
            tool: ?*const tools.Tool = null,
            execute: *const fn (
                request: *const Request,
                ctx: tools.Context,
                arena: Allocator,
            ) Allocator.Error!tools.Result,
        };

        pub const Step = union(enum) {
            /// The value that the tool passes to the callback.
            value: Value,
            ended: tools.Result,
            /// A restart is pending and the call did not end.
            restarting,
            aborted,
        };

        /// Waits for the next step and copies it into `arena`. Lets the tool go on
        /// after the value of the previous step. The wait is a safe point for `restart`.
        pub fn next(
            self: *Self,
            arena: Allocator,
            restart: ?*tools.Call.RestartPoint,
        ) Allocator.Error!Step {
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                std.debug.assert(!guard.value.in_next);
                guard.value.in_next = true;
            }
            defer {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                guard.value.in_next = false;
            }
            self.release(.more);
            var on_restart: Latch.Listener = .{ .event = &self.wake };
            const yield_latch = if (restart) |point| point.pending else null;
            if (yield_latch) |latch| {
                latch.listen(self.io, &on_restart);
                if (restart) |point| point.enterSafeWait();
            }
            defer if (yield_latch) |latch| {
                if (restart) |point| point.leaveSafeWait();
                latch.unlisten(self.io, &on_restart);
            };
            while (true) {
                self.wake.reset();
                if (try self.take(arena)) |step| return step;
                if (yield_latch != null) if (restart) |point| if (point.isPending()) {
                    point.markYielded(self.io, self.request.name);
                    return .restarting;
                };
                self.wake.wait(self.io) catch |err| switch (err) {
                    error.Canceled => return .aborted,
                };
            }
        }

        fn take(self: *Self, arena: Allocator) Allocator.Error!?Step {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const state = guard.value;
            if (state.result) |result| {
                const copy = try owned.dupe(arena, result);
                state.released = true;
                return .{ .ended = copy };
            }
            if (state.received) return null;
            const value = state.value orelse return null;
            const copy = try owned.dupe(arena, value);
            state.received = true;
            return .{ .value = copy };
        }

        /// Ends the call with `reply` as its result. The caller must have received a
        /// value and must call `next` to receive the final result after hooks run.
        pub fn finish(self: *Self, reply: Reply) Allocator.Error!void {
            const copy = try owned.dupe(self.gpa, reply);
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            std.debug.assert(guard.value.reply == null);
            guard.value.reply = copy;
            if (!guard.value.received) return;
            guard.value.value = null;
            guard.value.received = false;
            guard.value.answer = .{ .done = copy };
            self.answered.set(self.io);
        }

        /// Aborts the call. Does not wait for its end.
        pub fn cancel(self: *Self) void {
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                guard.value.released = true;
            }
            self.abort.set(self.io);
        }

        fn release(self: *Self, answer: Answer) void {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (!guard.value.received) return;
            guard.value.value = null;
            guard.value.received = false;
            guard.value.answer = answer;
            self.answered.set(self.io);
        }

        /// Passes `value` to the caller and waits for its answer.
        fn pass(self: *Self, value: Value) Answer {
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                guard.value.value = value;
                guard.value.answer = null;
            }
            self.wake.set(self.io);
            var on_abort: Latch.Listener = .{ .event = &self.answered };
            self.abort.listen(self.io, &on_abort);
            defer self.abort.unlisten(self.io, &on_abort);
            while (true) {
                self.answered.reset();
                {
                    const guard = self.state.lock(self.io);
                    defer guard.unlock(self.io);
                    if (guard.value.answer) |answer| return answer;
                    if (self.abort.isSet()) {
                        guard.value.value = null;
                        guard.value.received = false;
                        return .aborted;
                    }
                }
                self.answered.waitUncancelable(self.io);
            }
        }

        /// Makes the context of the call pass values to the caller.
        fn connect(self: *Self) void {
            if (Value == staged.Update) {
                self.receiver = .{ .ctx = self, .receive = receiveUpdate };
                self.ctx.call.receivers = (&self.receiver)[0..1];
            } else {
                self.ctx.call.callback = .{ .ctx = self, .call = passJson };
            }
        }

        fn passJson(ctx: *anyopaque, json: []const u8) tools.Callback.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return switch (self.pass(json)) {
                .more => .more,
                .done => |reply| .{ .done = reply },
                .aborted => .aborted,
            };
        }

        fn receiveUpdate(
            ctx: *anyopaque,
            _: Allocator,
            update: *staged.Update,
        ) Allocator.Error!staged.Receiver.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            switch (self.pass(update.*)) {
                .more => return .more,
                .done => |result| {
                    self.abort.set(self.io);
                    return .{ .end = .{ .success = result } };
                },
                .aborted => return .{ .end = staged.failure("interrupted") },
            }
        }

        fn run(self: *Self) void {
            const arena = self.arena_state.allocator();
            const result = self.request.execute(&self.request, self.ctx, arena) catch
                tools.fail(arena, "out of memory", .{});
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.result = result;
            self.wake.set(self.io);
        }

        fn canReap(self: *Self) bool {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            return guard.value.released and !guard.value.in_next and guard.value.result != null;
        }

        fn destroy(self: *Self) void {
            self.task.await(self.io);
            self.parent.unlisten(self.io, &self.on_parent);
            if (self.state.inner.reply) |reply| owned.deinit(self.gpa, reply);
            self.caller_arena.deinit();
            self.arena_state.deinit();
            self.gpa.destroy(self);
        }

        /// The watched calls of one script or tool call.
        pub const List = struct {
            calls: std.ArrayList(*Self) = .empty,

            /// Starts a call. `ctx` must stay valid until `deinit`.
            pub fn open(
                self: *List,
                gpa: Allocator,
                ctx: tools.Context,
                request: Request,
            ) (Allocator.Error || Io.ConcurrentError)!*Self {
                self.reap();
                try self.calls.ensureUnusedCapacity(gpa, 1);
                const io = ctx.env.io;
                const call = try gpa.create(Self);
                errdefer gpa.destroy(call);
                call.* = .{
                    .id = request.id,
                    .gpa = gpa,
                    .io = io,
                    .arena_state = .init(gpa),
                    .caller_arena = .init(gpa),
                    .request = request,
                    .ctx = ctx,
                    .parent = ctx.call.abort,
                    .task = undefined,
                };
                errdefer call.arena_state.deinit();
                const arena = call.arena_state.allocator();
                call.request.call_id = try arena.dupe(u8, request.call_id);
                call.request.name = try arena.dupe(u8, request.name);
                call.request.args_json = try arena.dupe(u8, request.args_json);
                call.request.stages = try owned.dupe(arena, request.stages);
                call.ctx.call.abort = &call.abort;
                if (request.stages == .all) call.ctx.call = call.ctx.call.nestedCall();
                call.ctx.call.restart = null;
                if (request.passes) call.connect();
                call.on_parent = .{ .latch = &call.abort };
                call.parent.listen(io, &call.on_parent);
                errdefer call.parent.unlisten(io, &call.on_parent);
                call.task = try io.concurrent(run, .{call});
                self.calls.appendAssumeCapacity(call);
                return call;
            }

            pub fn find(self: *const List, id: u32) ?*Self {
                for (self.calls.items) |call| if (call.id == id) return call;
                return null;
            }

            /// Frees the calls that ended and whose caller does not need them.
            fn reap(self: *List) void {
                var index = self.calls.items.len;
                while (index > 0) {
                    index -= 1;
                    const call = self.calls.items[index];
                    if (!call.canReap()) continue;
                    _ = self.calls.swapRemove(index);
                    call.destroy();
                }
            }

            /// Aborts the calls that still run and waits for them. No task may wait
            /// in `next`.
            pub fn deinit(self: *List, gpa: Allocator) void {
                for (self.calls.items) |call| if (!call.canReap()) call.cancelUnanswered();
                for (self.calls.items) |call| call.destroy();
                self.calls.deinit(gpa);
                self.* = undefined;
            }
        };

        /// Aborts the call unless it already has its result from the caller.
        fn cancelUnanswered(self: *Self) void {
            const done = done: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                break :done guard.value.reply != null;
            };
            if (!done) self.abort.set(self.io);
        }
    };
}

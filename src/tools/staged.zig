//! Runs tool calls whose stages return shared results and yield updates.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const shared_results = @import("../protocol/result.zig");
const Accumulator = shared_results.Accumulator;
const Result = shared_results.Result;
const ResultContent = shared_results.ResultContent;
const fixtures = @import("../protocol/testing.zig");
const registry_mod = @import("registry.zig");
const tools = @import("tools.zig");

/// A value that a call yields while it runs.
pub const Update = struct {
    /// Content to append to the content that the call yielded before.
    content: ?ResultContent = null,
    /// Ancillary JSON value for receivers. The result of the call does not
    /// contain it.
    details: ?protocol.Json = null,
    progress: Progress = .unchanged,

    /// A change to the one-line progress of the call.
    pub const Progress = union(enum) {
        unchanged,
        cleared,
        set: content.Block,
    };
};

/// How a call ended.
pub const Outcome = union(enum) {
    success: Result,
    failure: Result,
};

/// How a stage of a call ended.
pub const Stage = union(enum) {
    ended: Outcome,
    continued: Continued,

    pub const Continued = struct {
        /// The JSON value that the next stage receives.
        state: []const u8,
        /// The result of the call if it moves to the background here.
        offer: ?Result = null,
    };

    pub const Values = struct {
        result: ?Result = null,
        failure: ?Result = null,
        state: ?[]const u8 = null,
    };

    pub const Error = error{ ResultWithError, StateWithError, NoResult };

    /// The stage that returned `values`.
    pub fn of(values: Values) Error!Stage {
        if (values.failure) |problem| {
            if (values.result != null) return error.ResultWithError;
            if (values.state != null) return error.StateWithError;
            return .{ .ended = .{ .failure = problem } };
        }
        if (values.state) |state| return .{ .continued = .{ .state = state, .offer = values.result } };
        const result = values.result orelse return error.NoResult;
        return .{ .ended = .{ .success = result } };
    }
};

/// Receives the updates of a call in order. It can change an update before
/// the receivers after it get the update.
pub const Receiver = struct {
    ctx: *anyopaque,
    receive: *const fn (ctx: *anyopaque, arena: Allocator, update: *Update) Allocator.Error!Answer,

    pub const Answer = union(enum) {
        more,
        /// Ends the call with this outcome. Receivers after this one do not
        /// get the update.
        end: Outcome,
    };
};

/// Shows the text and progress that a call yields while it runs.
pub const Live = struct {
    gpa: Allocator,
    call: tools.Call,
    tool: []const u8,
    /// The start of a line that did not end yet.
    line: std.ArrayList(u8) = .empty,

    /// Shows the last line, and frees the receiver.
    pub fn deinit(self: *Live) void {
        if (self.line.items.len > 0) self.call.show(self.line.items);
        self.line.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn receiver(self: *Live) Receiver {
        return .{ .ctx = self, .receive = receive };
    }

    fn receive(ctx: *anyopaque, _: Allocator, update: *Update) Allocator.Error!Receiver.Answer {
        const self: *Live = @ptrCast(@alignCast(ctx));
        switch (update.progress) {
            .unchanged => {},
            .cleared => self.call.setProgress(self.tool, ""),
            .set => |block| self.call.setProgress(self.tool, block.text),
        }
        if (self.call.output == null) return .more;
        switch (update.content orelse return .more) {
            .text => |text| try self.write(text),
            .json => |json| {
                try self.endLine();
                try self.write(json.written());
                try self.endLine();
            },
            .image => {},
            .sequence => |items| for (items) |item| switch (item) {
                .text => |text| try self.write(text),
                .image => {},
            },
        }
        return .more;
    }

    fn write(self: *Live, text: []const u8) Allocator.Error!void {
        const last = std.mem.findScalarLast(u8, text, '\n') orelse return self.line.appendSlice(self.gpa, text);
        try self.line.appendSlice(self.gpa, text[0 .. last + 1]);
        self.call.show(self.line.items);
        self.line.clearRetainingCapacity();
        try self.line.appendSlice(self.gpa, text[last + 1 ..]);
    }

    fn endLine(self: *Live) Allocator.Error!void {
        if (self.line.items.len > 0) try self.write("\n");
    }
};

/// One stage of a tool. `state_json` is null for the first stage.
pub const Execute = *const fn (
    tool: *const tools.Tool,
    run: *Run,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
    state_json: ?[]const u8,
) Run.Error!Stage;

/// A call that ended.
pub const Completed = struct {
    const Separator = enum { none, after_json };

    /// A hook failed. Do not pass the diagnostic to another hook.
    withheld: bool = false,
    /// A final JSON yield may need a newline before the result text.
    separator: Separator = .none,
    outcome: Outcome,
    /// The content that the call yielded. The outcome does not contain it.
    yielded: ?ResultContent = null,

    /// Separate a final JSON yield from adjacent result text with one newline.
    pub fn separate(self: *Completed, arena: Allocator) Allocator.Error!void {
        if (self.separator == .none) return;
        const first = switch (self.outcome) {
            .success, .failure => |value| Run.firstText(value.content),
        };
        const add = first.len != 0 and first[0] != '\n';
        const value = self.yielded orelse return;
        const tail = switch (value) {
            .text => |text| text,
            .sequence => |items| if (items.len > 0 and items[items.len - 1] == .text)
                items[items.len - 1].text
            else
                return,
            .json, .image => return,
        };
        if (add == std.mem.endsWith(u8, tail, "\n")) return;
        const text = if (add) try arena.print("{s}\n", .{tail}) else tail[0 .. tail.len - 1];
        if (value == .sequence) {
            const items = try arena.dupe(ResultContent.Item, value.sequence);
            items[items.len - 1] = .{ .text = text };
            self.yielded = .{ .sequence = items };
        } else self.yielded = .{ .text = text };
    }

    /// The text and images that the model receives, in order.
    pub fn modelItems(self: Completed, arena: Allocator) Allocator.Error![]const ResultContent.Item {
        const result = switch (self.outcome) {
            .success, .failure => |result| result,
        };
        var accumulator: Accumulator = .{ .arena = arena };
        if (self.yielded) |value| try accumulator.append(value);
        if (result.content) |value| try accumulator.append(value);
        try accumulator.appendJob(result.job);
        return accumulator.finish();
    }
};

/// Why a run stopped.
pub const Ended = union(enum) {
    completed: Completed,
    paused: Paused,

    /// A call that can continue from a state.
    pub const Paused = struct {
        state: []const u8,
        /// The result of the call if it moves to the background here.
        offer: ?Result = null,
        separator: Completed.Separator = .none,
        yielded: ?ResultContent = null,
    };

    /// The end of the call that returned `result`. A call that did not reach
    /// its tool has only text.
    pub fn of(result: tools.Result) Ended {
        if (result.ended) |ended| return ended;
        const value: Result = .{ .content = .{ .text = result.text } };
        return .{ .completed = .{ .outcome = if (result.is_error) .{ .failure = value } else .{ .success = value } } };
    }

    /// Returns a completed call's tool result without its yielded content.
    pub fn withoutYielded(self: Ended, arena: Allocator) Allocator.Error!tools.Result {
        var final = self;
        final.completed.yielded = null;
        final.completed.separator = .none;
        return final.toolResult(arena);
    }

    /// The call as a tool result with the text and images for the model.
    pub fn toolResult(self: Ended, arena: Allocator) Allocator.Error!tools.Result {
        const completed = switch (self) {
            .completed => |completed| completed,
            .paused => |paused| return .{ .text = "", .next = paused.state, .ended = self },
        };
        var text: std.ArrayList(u8) = .empty;
        var images: std.ArrayList(tools.Image) = .empty;
        for (try completed.modelItems(arena)) |item| switch (item) {
            .text => |part| try text.appendSlice(arena, part),
            .image => |image| try images.append(arena, image),
        };
        return .{
            .text = text.items,
            .images = images.items,
            .is_error = completed.outcome == .failure,
            .ended = self,
        };
    }
};

/// Which stages a run executes.
pub const Until = enum {
    /// Every stage. Offers are dropped.
    completed,
    /// Every stage up to the first one that offers a result.
    offer,
    /// One stage.
    stage,
};

/// Whether a run keeps the content that the call yields.
pub const Yielded = enum { kept, discarded };

/// A running call. One task runs its stages. A stage can yield from several
/// tasks, which wait for each other.
pub const Run = struct {
    io: std.Io,
    abort: *const Latch,
    receivers: []const Receiver,
    keep: Yielded,
    job: ?tools.Jobs.Handle = null,
    live: ?*Live = null,
    state: Locked(State),

    const State = struct {
        /// Holds the results. It must outlive them.
        arena: Allocator,
        yielded: Accumulator,
        progress_arena: std.heap.ArenaAllocator,
        progress: ?content.Block = null,
        ended: ?Outcome = null,

        fn append(self: *State, value: ResultContent) Allocator.Error!void {
            switch (value) {
                .text, .json => try self.yielded.append(value),
                .image, .sequence => try self.yielded.append(try owned.dupe(self.arena, value)),
            }
        }

        fn setProgress(self: *State, change: Update.Progress) Allocator.Error!void {
            if (change == .unchanged) return;
            self.progress = null;
            _ = self.progress_arena.reset(.retain_capacity);
            if (change == .set) self.progress = try owned.dupe(self.progress_arena.allocator(), change.set);
        }

        fn interrupt(self: *State) error{Ended} {
            self.ended = failure("interrupted");
            return error.Ended;
        }

        fn complete(self: *State, outcome: Outcome) Allocator.Error!Ended {
            self.ended = outcome;
            self.progress = null;
            var completed: Completed = .{
                .outcome = outcome,
                .separator = self.separator(),
                .yielded = try self.takeYielded(),
            };
            try completed.separate(self.arena);
            return .{ .completed = completed };
        }

        fn separator(self: *const State) Completed.Separator {
            const text = self.yielded.text.items;
            if (!self.yielded.after_json or text.len == 0 or text[text.len - 1] == '\n') return .none;
            return .after_json;
        }

        fn takeYielded(self: *State) Allocator.Error!?ResultContent {
            return ResultContent.join(self.arena, try self.yielded.finish());
        }
    };

    pub const Error = Allocator.Error || error{
        /// The call ended while it yielded. The stage must return.
        Ended,
    };

    /// `gpa` holds the progress of the call, and `arena` holds its results.
    pub fn init(
        gpa: Allocator,
        arena: Allocator,
        io: std.Io,
        abort: *const Latch,
        receivers: []const Receiver,
        keep: Yielded,
    ) Run {
        return .{
            .io = io,
            .abort = abort,
            .receivers = receivers,
            .keep = keep,
            .state = .init(.{
                .arena = arena,
                .yielded = .{ .arena = arena },
                .progress_arena = .init(gpa),
            }),
        };
    }

    pub fn deinit(self: *Run) void {
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.progress_arena.deinit();
        }
        self.* = undefined;
    }

    /// Passes `update` to the receivers, and then adds its content to the
    /// yielded content. `arena` holds changes that receivers make.
    pub fn yield(self: *Run, arena: Allocator, update: Update) Error!void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const state = guard.value;
        if (state.ended != null) return error.Ended;
        if (self.abort.isSet()) return state.interrupt();
        var changed = update;
        for (self.receivers) |receiver| {
            switch (try receiver.receive(receiver.ctx, arena, &changed)) {
                .more => {},
                .end => |outcome| {
                    state.ended = try owned.dupe(state.arena, outcome);
                    break;
                },
            }
        }
        if (self.keep == .kept) if (changed.content) |value| try state.append(value);
        try state.setProgress(changed.progress);
        if (state.ended != null) return error.Ended;
        if (self.abort.isSet()) return state.interrupt();
    }

    /// Copies the progress of the call. Null when it has none.
    pub fn progress(self: *Run, arena: Allocator) Allocator.Error!?content.Block {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return owned.dupe(arena, guard.value.progress);
    }

    /// Runs the stages of a call from `state_json`, or from the first stage
    /// if it is null. A run is used for one call.
    pub fn drive(
        self: *Run,
        tool: *const tools.Tool,
        execute: Execute,
        ctx: tools.Context,
        args_json: []const u8,
        state_json: ?[]const u8,
        until: Until,
    ) Allocator.Error!Ended {
        const gpa = ctx.env.gpa orelse std.heap.page_allocator;
        var scratch: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) };
        defer for (&scratch) |*arena| arena.deinit();
        var step_ctx = ctx;
        if (state_json != null) step_ctx.turn = null;
        var next_json = state_json;
        const limit = if (self.job != null) tools.max_background_stages else tools.max_foreground_stages;
        for (0..limit + 1) |index| {
            if (self.abort.isSet()) return self.complete(failure("interrupted"));
            const arena = &scratch[index % scratch.len];
            _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
            const stage: ?Stage = execute(
                tool,
                self,
                step_ctx,
                arena.allocator(),
                args_json,
                next_json,
            ) catch |err| switch (err) {
                error.OutOfMemory => |oom| return oom,
                error.Ended => null,
            };
            const next = blk: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                const state = guard.value;
                if (state.ended) |outcome| return state.complete(outcome);
                const accepted = switch (stage orelse return state.complete(failure("interrupted"))) {
                    .ended => |outcome| return state.complete(try owned.dupe(state.arena, outcome)),
                    .continued => |next| next,
                };
                if (try stateProblem(arena.allocator(), accepted.state)) |problem| {
                    return state.complete(failure(problem));
                }
                const pauses = switch (until) {
                    .completed => false,
                    .offer => accepted.offer != null,
                    .stage => true,
                };
                if (pauses) return .{ .paused = .{
                    .offer = try owned.dupe(state.arena, accepted.offer),
                    .state = try state.arena.dupe(u8, accepted.state),
                    .separator = state.separator(),
                    .yielded = try state.takeYielded(),
                } };
                break :blk accepted;
            };
            if (self.job) |job| {
                const pending = if (self.live) |live| live.line.items else "";
                const output = try job.saveOutput(arena.allocator(), pending);
                job.setNext(next.state, output) catch |err| {
                    job.discardCheckpoint();
                    return self.complete(failure(switch (err) {
                        error.ArgumentsTooLarge => std.fmt.comptimePrint("tool arguments exceed {d} bytes", .{
                            tools.Jobs.max_restart_args_bytes,
                        }),
                        error.StateTooLarge => std.fmt.comptimePrint("continue state exceeds {d} bytes", .{
                            tools.max_continue_state_bytes,
                        }),
                        error.OutOfMemory => "out of memory",
                    }));
                };
            }
            next_json = next.state;
            step_ctx.turn = null;
        }
        return self.complete(failure("tool exceeded maximum continue steps"));
    }

    fn complete(self: *Run, outcome: Outcome) Allocator.Error!Ended {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.complete(outcome);
    }

    fn firstText(value: ?ResultContent) []const u8 {
        return switch (value orelse return "") {
            .text => |text| text,
            .json, .image => "",
            .sequence => |items| if (items.len > 0 and items[0] == .text) items[0].text else "",
        };
    }

    fn stateProblem(arena: Allocator, state: []const u8) Allocator.Error!?[]const u8 {
        if (state.len > tools.max_continue_state_bytes) {
            return std.fmt.comptimePrint("continue state exceeds {d} bytes", .{tools.max_continue_state_bytes});
        }
        return if (try std.json.validate(arena, state)) null else "invalid continue state";
    }
};

/// A failure with `text` as its content.
pub fn failure(text: []const u8) Outcome {
    return .{ .failure = .{ .content = .{ .text = text } } };
}

const testing = std.testing;

const png: content.Image = .{ .media_type = "image/png", .data = fixtures.result_png };

/// A tool that runs one scripted step for each stage, and records the
/// updates that it delivers.
const Script = struct {
    io: std.Io,
    steps: []const Step,
    answer_at: usize = std.math.maxInt(usize),
    answer: Outcome = .{ .success = .{} },
    edit: ?ResultContent = null,
    abort_at: usize = std.math.maxInt(usize),
    abort: Latch = .{},
    stages: usize = 0,
    received: usize = 0,
    refused: usize = 0,
    details: std.ArrayList(u8) = .empty,
    progress: std.ArrayList(u8) = .empty,

    const Step = struct {
        updates: []const Update = &.{},
        values: Stage.Values,
    };

    fn execute(
        tool: *const tools.Tool,
        run: *Run,
        ctx: tools.Context,
        arena: Allocator,
        _: []const u8,
        state: ?[]const u8,
    ) Run.Error!Stage {
        // lint-ignore: J011 -- drive sets the context of the tool
        const self: *Script = @ptrCast(@alignCast(tool.ctx.?));
        const index = if (state) |text| std.fmt.parseInt(usize, text, 10) catch unreachable else 0;
        std.debug.assert((ctx.turn == null) == (state != null));
        self.stages += 1;
        const step = self.steps[index];
        for (step.updates) |update| {
            const copy = try owned.dupe(arena, update);
            run.yield(arena, copy) catch |err| {
                self.refused += 1;
                std.debug.assert(run.yield(arena, copy) == error.Ended);
                return err;
            };
            if (try run.progress(arena)) |line| {
                self.progress.appendSlice(testing.allocator, line.text) catch return error.OutOfMemory;
            }
            self.progress.append(testing.allocator, '|') catch return error.OutOfMemory;
        }
        return Stage.of(try owned.dupe(arena, step.values)) catch unreachable;
    }

    fn receive(ctx: *anyopaque, _: Allocator, update: *Update) Allocator.Error!Receiver.Answer {
        const self: *Script = @ptrCast(@alignCast(ctx));
        defer self.received += 1;
        if (update.details) |details| try self.details.appendSlice(testing.allocator, details.text);
        if (self.edit) |value| update.content = value;
        if (self.received == self.abort_at) self.abort.set(self.io);
        return if (self.received == self.answer_at) .{ .end = self.answer } else .more;
    }

    fn drive(self: *Script, arena: Allocator, until: Until) !Ended {
        const tool: tools.Tool = .{ .name = "script", .description = "", .parameters_json = "{}", .ctx = self };
        const receivers = [_]Receiver{.{ .ctx = self, .receive = receive }};
        var run: Run = .init(testing.allocator, arena, self.io, &self.abort, &receivers, .kept);
        defer run.deinit();
        const ctx: tools.Context = .{
            .env = .{ .io = self.io, .gpa = testing.allocator, .environ = .empty },
            .call = .{ .abort = &self.abort },
            .turn = .{},
        };
        const ended = try run.drive(&tool, execute, ctx, "{}", null, until);
        if (ended == .completed) try testing.expectEqual(null, try run.progress(arena));
        return ended;
    }

    fn deinit(self: *Script) void {
        self.details.deinit(testing.allocator);
        self.progress.deinit(testing.allocator);
        self.* = undefined;
    }
};

fn expectJson(arena: Allocator, expected: []const u8, value: anytype) !void {
    try testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(arena, value, .{}));
}

test "a stage returns a result, an error, or a state with an optional result" {
    const result: Result = .{ .content = .{ .text = "a" } };
    try testing.expect((try Stage.of(.{ .result = .{} })).ended == .success);
    try testing.expect((try Stage.of(.{ .failure = result })).ended == .failure);
    try testing.expectEqual(null, (try Stage.of(.{ .state = "1" })).continued.offer);
    try testing.expect((try Stage.of(.{ .state = "1", .result = result })).continued.offer != null);
    try testing.expectError(error.NoResult, Stage.of(.{}));
    try testing.expectError(error.ResultWithError, Stage.of(.{ .result = .{}, .failure = .{} }));
    try testing.expectError(error.StateWithError, Stage.of(.{ .failure = .{}, .state = "1" }));
}

test "a call keeps yielded content apart from the result of its last stage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{ .io = testing.io, .steps = &.{
        .{
            .updates = &.{
                .{ .content = .{ .text = "one " }, .details = .{ .text = "1" } },
                .{ .content = .{ .text = "two" } },
                .{ .content = .{ .image = png } },
            },
            .values = .{ .state = "1", .result = .{ .content = .{ .text = "dropped offer" } } },
        },
        .{
            .updates = &.{.{ .content = .{ .json = .{ .text = "{\"a\":1}" } }, .details = .{ .text = "2" } }},
            .values = .{ .result = .{ .content = .{ .text = "three" }, .details = .{ .text = "3" } } },
        },
    } };
    defer script.deinit();
    const completed = (try script.drive(arena, .completed)).completed;
    try testing.expectEqualStrings("12", script.details.items);
    const image_json = "{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ fixtures.result_png ++ "\"}}";
    try expectJson(
        arena,
        "{\"sequence\":[{\"text\":\"one two\"}," ++ image_json ++ ",{\"text\":\"{\\\"a\\\":1}\\n\"}]}",
        completed.yielded,
    );
    try expectJson(arena, "{\"content\":{\"text\":\"three\"},\"details\":3}", completed.outcome.success);
    try expectJson(
        arena,
        "[{\"text\":\"one two\"}," ++ image_json ++ ",{\"text\":\"{\\\"a\\\":1}\\nthree\"}]",
        try completed.modelItems(arena),
    );
}

test "yielded content and a result join as if they were one list of values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_]ResultContent{
        .{ .text = "" },
        .{ .text = "a" },
        .{ .text = "\nb\n" },
        .{ .json = .{} },
        .{ .json = .{ .text = "false" } },
        .{ .image = png },
        .{ .sequence = &.{ .{ .text = "c" }, .{ .image = png }, .{ .text = "d" } } },
    };
    for (values) |first| for (values) |second| for (values) |last| {
        var script: Script = .{ .io = testing.io, .steps = &.{.{
            .updates = &.{ .{ .content = first }, .{ .content = second } },
            .values = .{ .result = .{ .content = last } },
        }} };
        defer script.deinit();
        const completed = (try script.drive(arena, .completed)).completed;
        var expected: Accumulator = .{ .arena = arena };
        for ([_]ResultContent{ first, second, last }) |value| try expected.append(value);
        try testing.expectEqualDeep(try expected.finish(), try completed.modelItems(arena));
    };
}

test "progress stays until an update replaces or clears it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var script: Script = .{ .io = testing.io, .steps = &.{
        .{
            .updates = &.{
                .{ .progress = .{ .set = .{ .text = "Searching" } } },
                .{ .content = .{ .text = "a" } },
                .{ .content = .{ .text = "b" }, .progress = .{ .set = .{ .text = "99%" } } },
            },
            .values = .{ .state = "1" },
        },
        .{ .updates = &.{ .{}, .{ .progress = .cleared } }, .values = .{ .result = .{} } },
    } };
    defer script.deinit();
    const completed = (try script.drive(arena_state.allocator(), .completed)).completed;
    try testing.expectEqualStrings("Searching|Searching|99%|99%||", script.progress.items);
    try testing.expectEqualStrings("ab", completed.yielded.?.text);
}

test "a failure keeps the content yielded before it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{ .io = testing.io, .steps = &.{.{
        .updates = &.{.{ .content = .{ .text = "partial\n" } }},
        .values = .{ .failure = .{ .content = .{ .json = .{ .text = "{\"code\":2}" } } } },
    }} };
    defer script.deinit();
    const completed = (try script.drive(arena, .completed)).completed;
    try expectJson(arena, "{\"content\":{\"json\":{\"code\":2}}}", completed.outcome.failure);
    try expectJson(arena, "[{\"text\":\"partial\\n{\\\"code\\\":2}\"}]", try completed.modelItems(arena));
}

test "a receiver ends the call with a result and no later stage runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{
        .io = testing.io,
        .steps = &.{
            .{
                .updates = &.{ .{ .content = .{ .text = "a" } }, .{ .content = .{ .text = "b" } }, .{} },
                .values = .{ .state = "1" },
            },
            .{ .values = .{ .result = .{} } },
        },
        .answer_at = 1,
        .answer = .{ .success = .{ .content = .{ .text = "enough" } } },
    };
    defer script.deinit();
    const completed = (try script.drive(arena, .completed)).completed;
    try testing.expectEqualStrings("enough", completed.outcome.success.content.?.text);
    try testing.expectEqualStrings("ab", completed.yielded.?.text);
    try testing.expectEqual(1, script.stages);
    try testing.expectEqual(2, script.received);
}

test "a receiver changes the content that a call keeps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var script: Script = .{
        .io = testing.io,
        .steps = &.{.{ .updates = &.{.{ .content = .{ .text = "secret" } }}, .values = .{ .result = .{} } }},
        .edit = .{ .text = "redacted" },
    };
    defer script.deinit();
    const completed = (try script.drive(arena_state.allocator(), .completed)).completed;
    try testing.expectEqualStrings("redacted", completed.yielded.?.text);
}

test "a call that is aborted while it yields ends as interrupted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var script: Script = .{
        .io = testing.io,
        .steps = &.{.{
            .updates = &.{ .{ .content = .{ .text = "a" } }, .{ .content = .{ .text = "b" } } },
            .values = .{ .result = .{} },
        }},
        .abort_at = 0,
    };
    defer script.deinit();
    const completed = (try script.drive(arena_state.allocator(), .completed)).completed;
    try testing.expectEqualStrings("interrupted", completed.outcome.failure.content.?.text);
    try testing.expectEqualStrings("a", completed.yielded.?.text);
    try testing.expectEqual(1, script.received);
}

test "a run stops at the first stage that offers a result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{ .io = testing.io, .steps = &.{
        .{ .values = .{ .state = "1" } },
        .{
            .updates = &.{.{ .content = .{ .text = "a" } }},
            .values = .{ .state = "2", .result = .{ .details = .{} } },
        },
        .{ .values = .{ .result = .{} } },
    } };
    defer script.deinit();
    const offered = (try script.drive(arena, .offer)).paused;
    try expectJson(arena, "{\"details\":null}", offered.offer);
    try testing.expectEqualStrings("2", offered.state);
    try testing.expectEqualStrings("a", offered.yielded.?.text);
    try testing.expectEqual(2, script.stages);
}

test "a call fails when its state is not JSON or its stages do not end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "{", "invalid continue state" },
        .{ "0", "tool exceeded maximum continue steps" },
    }) |case| {
        var script: Script = .{ .io = testing.io, .steps = &.{.{ .values = .{ .state = case[0] } }} };
        defer script.deinit();
        const completed = (try script.drive(arena, .completed)).completed;
        try testing.expectEqualStrings(case[1], completed.outcome.failure.content.?.text);
    }
}

test "a launched call shows its text by line, and its progress" {
    const Shown = struct {
        arena: Allocator,
        text: std.ArrayList(u8) = .empty,

        const Self = @This();

        fn send(ctx: *anyopaque, id: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.text.print(self.arena, "[{s} {s}]", .{ id, text }) catch return;
        }

        fn set(ctx: *anyopaque, _: []const u8, tool: []const u8, _: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.text.print(self.arena, "<{s} {s}>", .{ tool, text }) catch return;
        }

        fn stage(
            _: *const tools.Tool,
            run: *Run,
            _: tools.Context,
            arena: Allocator,
            _: []const u8,
            _: ?[]const u8,
        ) Run.Error!Stage {
            try run.yield(arena, .{
                .content = .{ .text = "on" },
                .progress = .{ .set = try .init(arena, &.{.{ .text = "half" }}) },
            });
            try run.yield(arena, .{ .content = .{ .text = "e\ntwo\nthr" } });
            try run.yield(arena, .{ .content = .{ .json = .{ .text = "{\"a\":1}" } }, .progress = .cleared });
            try run.yield(arena, .{ .content = .{ .json = .{} } });
            try run.yield(arena, .{ .content = .{ .text = "end" } });
            return .{ .ended = .{ .success = .{ .content = .{ .text = "done" } } } };
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var builder: registry_mod.Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "s", .description = "", .parameters_json = "{}", .stage = Shown.stage });
    const registry = builder.registry();
    var shown: Shown = .{ .arena = arena };
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    ctx.call.call_id = "c1";
    ctx.call.output = .{ .ctx = &shown, .send = Shown.send };
    ctx.call.progress = .{ .ctx = &shown, .set = Shown.set };
    const result = registry.call(ctx, arena, "s", "{\"x\":1}");
    try testing.expectEqualStrings(
        "<s half>[c1 one\ntwo\n]<s >[c1 thr\n][c1 {\"a\":1}\n][c1 null\n][c1 end]",
        shown.text.items,
    );
    try testing.expectEqualStrings("one\ntwo\nthr\n{\"a\":1}\nnull\nenddone", result.text);
    const call = (try registry.renderCall(arena, .{}, "s", "{\"x\":1}")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{\"x\":1}", try content.plain(arena, call.summary));
}

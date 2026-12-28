//! One turn. It sends requests to the model and runs the calls in each reply,
//! until the model replies without calls. Each request, with its reply and
//! that reply's calls, is one step.
//!
//! A turn only decides. It receives events and returns commands. The loop
//! runs the commands and sends their results back as events. When a command
//! fails for lack of memory, the loop skips the commands after it and sends
//! the turn `out_of_memory`.

const std = @import("std");
const assert = std.debug.assert;

const provider = @import("../providers/provider.zig");

const Turn = @This();

state: State = .waiting_model,
/// Set on interrupt. The turn stops or steers after the active worker replies.
interrupted: ?Interrupt = null,
/// Set when a restart is latched. The turn finishes with `.paused` at the next
/// safe step boundary instead of starting another model request.
pause_at_step_end: bool = false,
/// Set after emitting `.keep_reply` until the next non-OOM event so OOM in
/// `keep_reply` still drops shown calls.
unkept_reply: bool = false,
/// Set when auto compaction fails. It is not tried again in this turn.
auto_failed: bool = false,
/// Set when the current request was compacted after it was too long. Until a
/// reply finishes, neither kind of compaction runs again.
overflowed: bool = false,
/// Retries already used for the current request. Resets on a finished reply.
retries: u8 = 0,
/// Maximum automatic retries per request.
max_retries: u8 = 3,
/// Consecutive steps whose tool calls were truncated at the token limit.
truncations: u8 = 0,
/// Maximum consecutive truncated tool-call steps that ask again before ending.
max_truncations: u8 = 2,

/// The largest number of commands for one event.
pub const max_commands = 8;

pub const Commands = std.ArrayList(Command);

pub const State = union(enum) {
    /// Waits for the selected model's catalog.
    waiting_model,
    /// Waits for the conversation summary.
    compacting: enum { auto, overflow },
    /// Waits while servers connect and list their tools.
    waiting_tools,
    /// Waits for the `step_start` hooks.
    preparing,
    /// Waits until the provider stream ends.
    streaming,
    /// Waits before retrying a transient stream failure.
    retrying,
    /// Waits for the reply's calls, in order.
    calling: struct {
        calls: u32,
        /// Index of the first unfinished call.
        next: u32 = 0,
        /// The phase of the calls from `next` on that run together.
        phase: enum {
            /// Waits for the `tool_call` hooks.
            checking,
            /// Waits for the calls that the hooks allow.
            running,
            /// Waits for the `tool_result` hooks.
            changing,
        } = .checking,
    },
    /// Waits for the `step_end` hooks.
    ending_step: AfterStep,
    done,
};

pub const AfterStep = enum {
    next_step,
    compact_overflow,
    stop,
    finish,
};

pub const Compaction = enum {
    /// The conversation passed the model's limit.
    auto,
    /// The provider refused the request as too long.
    overflow,
    /// The user asked for it. Only the loop sends it, outside a turn.
    manual,
};

pub const Interrupt = enum {
    /// End the turn and notify the user.
    stop,
    /// Redirect the turn to newly queued input without ending it or showing a notice.
    steer,
};

pub const Event = union(enum) {
    /// Answer to `check_model` or later catalog news about a pending model.
    model: Model,
    compacted: enum { ok, failed },
    /// Tools are ready or the wait timed out.
    tools_ready,
    prepared,
    streamed: Streamed,
    /// Retry backoff wait finished or was interrupted.
    retried,
    /// The `tool_call` hooks ran.
    checked,
    /// The calls that the hooks allow ran.
    ran,
    /// Number of calls finished.
    called: u32,
    /// The `step_end` hooks ran.
    step_ended,
    /// Stop at the next safe step boundary so the core can restart and resume.
    pause_at_step_end,
    interrupt: Interrupt,
    out_of_memory,
};

pub const Model = union(enum) {
    ready: struct { over_limit: bool },
    pending,
    /// The prompt's model is not in the catalog.
    unavailable,
};

pub const Streamed = union(enum) {
    failed: struct { overflow: bool, retryable: bool = false },
    out_of_memory,
    finished: struct {
        reason: provider.Finish,
        calls: u32,
        /// Events came during the request. They are not in the history yet.
        events_pending: bool,
    },
};

pub const Command = union(enum) {
    /// Resets the agent's abort latch before starting a steered step.
    reset_abort,
    /// Adds waiting events to the history.
    add_events,
    /// Answers with `model`.
    check_model,
    /// Writes the selection to the journal when it changed.
    record_selection,
    /// Answers with `compacted`.
    compact: Compaction,
    /// Records the summary's usage, and the summary when it came.
    record_summary,
    /// Answers with `tools_ready`.
    wait_tools,
    /// Adds the user's steered prompts to the history.
    add_prompts,
    /// Runs the `step_start` hooks. Answers with `prepared`.
    prepare,
    /// Sends the request. Answers with `streamed`.
    stream,
    record_usage,
    /// Marks each call shown during the stream as not run.
    drop_shown,
    discard_stream,
    /// Waits before retrying attempt `1..max_retries`. Answers with `retried`.
    wait_retry: u8,
    /// Adds the reply to the history and the journal.
    keep_reply,
    /// Adds the reply's text to the history and the journal, without its
    /// thinking and calls.
    keep_text,
    answer_calls: Unrun,
    /// Runs the `tool_call` hooks of the calls from this index, up to the
    /// batch limit. Answers with `checked`.
    check: u32,
    /// Runs the checked calls that the hooks allow. Answers with `ran`.
    call,
    /// Runs the `tool_result` hooks on the results of the calls that ran, and
    /// answers the calls that did not run. Answers with `called`.
    change,
    skip_calls: u32,
    /// Runs the `step_end` hooks. Answers with `step_ended`.
    end_step,
    /// Adds a stop/interrupt event to history and journal using the stop reason
    /// or `"interrupted"`.
    record_interrupted,
    notice: Problem,
    end: Outcome,
};

pub const Unrun = enum {
    /// The reply ended before it was complete.
    ended_early,
    /// The reply reached the token limit.
    truncated,
};

pub const Problem = enum {
    interrupted,
    model_unavailable,
    provider_error,
    filtered,
    ended_early,
    token_limit,
};

pub const Outcome = enum { done, paused, out_of_memory };

pub fn begin(self: *Turn, out: *Commands) void {
    assert(self.state == .waiting_model);
    self.requestModel(out);
}

/// Processes `event` and appends resulting commands to `out` (capacity
/// `max_commands`). After `end`, only `interrupt` and `out_of_memory` are valid.
pub fn handle(self: *Turn, event: Event, out: *Commands) void {
    if (self.state == .done) {
        assert(event == .interrupt or event == .out_of_memory or event == .pause_at_step_end);
    }
    if (event != .out_of_memory) self.unkept_reply = false;
    switch (event) {
        .pause_at_step_end => {
            self.pause_at_step_end = true;
            if (self.state == .waiting_model) self.finish(.paused, out);
        },
        .interrupt => |kind| self.interrupt(kind, out),
        .out_of_memory => self.fail(out),
        .model => |model| self.modelKnown(model, out),
        .compacted => |result| self.compacted(result, out),
        .tools_ready => {
            assert(self.state == .waiting_tools);
            if (self.interrupted != null) return self.onInterrupted(out);
            if (self.pause_at_step_end) return self.finish(.paused, out);
            self.state = .preparing;
            out.appendAssumeCapacity(.add_prompts);
            out.appendAssumeCapacity(.prepare);
        },
        .prepared => {
            assert(self.state == .preparing);
            if (self.interrupted != null) return self.endStep(.stop, out);
            if (self.pause_at_step_end) return self.finish(.paused, out);
            self.state = .streaming;
            out.appendAssumeCapacity(.stream);
        },
        .streamed => |streamed| self.streamEnded(streamed, out),
        .retried => {
            assert(self.state == .retrying);
            if (self.interrupted != null) return self.endStep(.stop, out);
            if (self.pause_at_step_end) return self.finish(.paused, out);
            self.state = .streaming;
            out.appendAssumeCapacity(.stream);
        },
        .checked => self.checked(out),
        .ran => {
            assert(self.state.calling.phase == .running);
            self.state.calling.phase = .changing;
            out.appendAssumeCapacity(.change);
        },
        .called => |count| self.callsEnded(count, out),
        .step_ended => self.stepEnded(out),
    }
}

fn requestModel(self: *Turn, out: *Commands) void {
    self.state = .waiting_model;
    self.retries = 0;
    out.appendAssumeCapacity(.add_events);
    out.appendAssumeCapacity(.check_model);
}

fn interrupt(self: *Turn, kind: Interrupt, out: *Commands) void {
    if (self.state == .done) return;
    if (self.interrupted == .stop) return;
    if (self.interrupted == .steer and kind == .steer) return;
    self.interrupted = kind;
    switch (self.state) {
        .waiting_model => self.onInterrupted(out),
        .waiting_tools, .compacting, .preparing, .streaming, .retrying, .calling, .ending_step => {},
        .done => unreachable,
    }
}

fn fail(self: *Turn, out: *Commands) void {
    if (self.unkept_reply) out.appendAssumeCapacity(.drop_shown);
    self.unkept_reply = false;
    self.finish(.out_of_memory, out);
}

fn modelKnown(self: *Turn, model: Model, out: *Commands) void {
    assert(self.state == .waiting_model);
    switch (model) {
        .pending => {},
        .unavailable => {
            out.appendAssumeCapacity(.{ .notice = .model_unavailable });
            self.finish(.done, out);
        },
        .ready => |known| {
            out.appendAssumeCapacity(.record_selection);
            if (known.over_limit and !self.auto_failed and !self.overflowed) {
                self.compact(.auto, out);
            } else {
                self.waitTools(out);
            }
        },
    }
}

fn compact(self: *Turn, why: @FieldType(State, "compacting"), out: *Commands) void {
    self.state = .{ .compacting = why };
    out.appendAssumeCapacity(.{ .compact = switch (why) {
        .auto => .auto,
        .overflow => .overflow,
    } });
}

fn compacted(self: *Turn, result: @FieldType(Event, "compacted"), out: *Commands) void {
    const why = self.state.compacting;
    // A failed or interrupted summary request was billed too.
    out.appendAssumeCapacity(.record_summary);
    if (self.interrupted != null) return self.onInterrupted(out);
    if (self.pause_at_step_end) return self.finish(.paused, out);
    switch (why) {
        .auto => {
            if (result == .failed) self.auto_failed = true;
            self.waitTools(out);
        },
        .overflow => switch (result) {
            .ok => self.requestModel(out),
            .failed => self.finish(.done, out),
        },
    }
}

fn waitTools(self: *Turn, out: *Commands) void {
    self.state = .waiting_tools;
    out.appendAssumeCapacity(.wait_tools);
}

fn streamEnded(self: *Turn, streamed: Streamed, out: *Commands) void {
    assert(self.state == .streaming);
    // Failed and interrupted requests still incur billing.
    out.appendAssumeCapacity(.record_usage);
    switch (streamed) {
        .out_of_memory => {
            out.appendAssumeCapacity(.drop_shown);
            self.finish(.out_of_memory, out);
        },
        .failed => |failed| {
            if (self.interrupted != null) {
                out.appendAssumeCapacity(.drop_shown);
                out.appendAssumeCapacity(.keep_text);
                return self.endStep(.stop, out);
            }
            if (failed.retryable and self.retries < self.max_retries) {
                self.retries += 1;
                self.state = .retrying;
                out.appendAssumeCapacity(.discard_stream);
                out.appendAssumeCapacity(.{ .wait_retry = self.retries });
                return;
            }
            out.appendAssumeCapacity(.drop_shown);
            if (failed.overflow and !self.overflowed) {
                self.overflowed = true;
                return self.endStep(.compact_overflow, out);
            }
            out.appendAssumeCapacity(.{ .notice = .provider_error });
            self.endStep(.finish, out);
        },
        .finished => |reply| {
            self.retries = 0;
            self.overflowed = false;
            // A partial reply can hold incomplete calls.
            if (self.interrupted != null) {
                out.appendAssumeCapacity(.drop_shown);
                out.appendAssumeCapacity(.keep_text);
                return self.endStep(.stop, out);
            }
            self.unkept_reply = true;
            out.appendAssumeCapacity(.keep_reply);
            self.replied(reply, out);
        },
    }
}

fn replied(self: *Turn, reply: @FieldType(Streamed, "finished"), out: *Commands) void {
    switch (reply.reason) {
        .filtered, .other => {
            out.appendAssumeCapacity(.{ .answer_calls = .ended_early });
            out.appendAssumeCapacity(.{ .notice = if (reply.reason == .filtered) .filtered else .ended_early });
            return self.endStep(.finish, out);
        },
        .stop, .length, .tool_calls => {},
    }
    if (reply.reason != .length) self.truncations = 0;
    if (reply.calls == 0) {
        if (reply.reason == .length) out.appendAssumeCapacity(.{ .notice = .token_limit });
        if (reply.events_pending) return self.endStep(.next_step, out);
        return self.endStep(.finish, out);
    }
    if (reply.reason == .length) {
        out.appendAssumeCapacity(.{ .answer_calls = .truncated });
        if (self.truncations < self.max_truncations) {
            self.truncations += 1;
            return self.endStep(.next_step, out);
        }
        out.appendAssumeCapacity(.{ .notice = .token_limit });
        return self.endStep(.finish, out);
    }
    self.state = .{ .calling = .{ .calls = reply.calls } };
    out.appendAssumeCapacity(.{ .check = 0 });
}

fn checked(self: *Turn, out: *Commands) void {
    assert(self.state.calling.phase == .checking);
    if (self.interrupted != null) {
        self.state.calling.phase = .changing;
        out.appendAssumeCapacity(.change);
    } else {
        self.state.calling.phase = .running;
        out.appendAssumeCapacity(.call);
    }
}

fn callsEnded(self: *Turn, count: u32, out: *Commands) void {
    var calling = self.state.calling;
    assert(calling.phase == .changing);
    assert(count > 0);
    assert(calling.next + count <= calling.calls);
    calling.next += count;
    calling.phase = .checking;
    self.state = .{ .calling = calling };
    if (self.interrupted != null) {
        if (calling.next < calling.calls) out.appendAssumeCapacity(.{ .skip_calls = calling.next });
        return self.endStep(.stop, out);
    }
    if (calling.next < calling.calls) return out.appendAssumeCapacity(.{ .check = calling.next });
    self.endStep(.next_step, out);
}

fn endStep(self: *Turn, after: AfterStep, out: *Commands) void {
    self.state = .{ .ending_step = after };
    out.appendAssumeCapacity(.end_step);
}

fn stepEnded(self: *Turn, out: *Commands) void {
    const after = self.state.ending_step;
    switch (after) {
        .next_step => {
            if (self.interrupted != null) return self.onInterrupted(out);
            if (self.pause_at_step_end) return self.finish(.paused, out);
            self.requestModel(out);
        },
        .compact_overflow => {
            if (self.interrupted != null) return self.onInterrupted(out);
            if (self.pause_at_step_end) return self.finish(.paused, out);
            self.compact(.overflow, out);
        },
        .stop => self.onInterrupted(out),
        .finish => if (self.interrupted == .steer) self.onInterrupted(out) else self.finish(.done, out),
    }
}

fn onInterrupted(self: *Turn, out: *Commands) void {
    const kind = self.interrupted orelse unreachable;
    switch (kind) {
        .stop => {
            out.appendAssumeCapacity(.record_interrupted);
            out.appendAssumeCapacity(.{ .notice = .interrupted });
            self.finish(.done, out);
        },
        .steer => {
            self.interrupted = null;
            self.truncations = 0;
            self.overflowed = false;
            out.appendAssumeCapacity(.reset_abort);
            self.requestModel(out);
        },
    }
}

fn finish(self: *Turn, outcome: Outcome, out: *Commands) void {
    self.state = .done;
    out.appendAssumeCapacity(.{ .end = outcome });
}

const testing = std.testing;

const Step = struct { Event, []const Command };

/// Begins a turn and sends it each event, checking the commands for each.
fn expectSteps(turn: *Turn, steps: []const Step) !void {
    var buffer: [max_commands]Command = undefined;
    var out: Commands = .initBuffer(&buffer);
    turn.begin(&out);
    try testing.expectEqualDeep(@as([]const Command, &.{ .add_events, .check_model }), out.items);
    for (steps) |step| {
        out.clearRetainingCapacity();
        turn.handle(step[0], &out);
        try testing.expectEqualDeep(step[1], out.items);
    }
}

const ready: Event = .{ .model = .{ .ready = .{ .over_limit = false } } };
/// The steps from a ready model to a streaming request.
const to_stream = [_]Step{
    .{ ready, &.{ .record_selection, .wait_tools } },
    .{ .tools_ready, &.{ .add_prompts, .prepare } },
    .{ .prepared, &.{.stream} },
};

fn finished(reason: provider.Finish, calls: u32) Event {
    return .{ .streamed = .{ .finished = .{ .reason = reason, .calls = calls, .events_pending = false } } };
}

test "a reply without calls ends the turn" {
    var turn: Turn = .{};
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });
    try testing.expectEqual(.done, turn.state);
}

test "a turn waits for a pending model and ends when the model is unavailable" {
    var turn: Turn = .{};
    try expectSteps(&turn, &.{
        .{ .{ .model = .pending }, &.{} },
        .{ .{ .model = .pending }, &.{} },
        .{ .{ .model = .unavailable }, &.{ .{ .notice = .model_unavailable }, .{ .end = .done } } },
    });
}

test "a reply's calls run in batches, then the turn asks again" {
    var turn: Turn = .{};
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 2 }, &.{.{ .check = 2 }} },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &.{ .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });
}

test "events during a reply without calls get their own reply" {
    var turn: Turn = .{};
    const with_events: Event = .{ .streamed = .{
        .finished = .{ .reason = .stop, .calls = 0, .events_pending = true },
    } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ with_events, &.{ .record_usage, .keep_reply, .end_step } },
        .{ .step_ended, &.{ .add_events, .check_model } },
    });
}

test "calls get a result when the reply ends early or reaches the token limit" {
    const kept = [_]Command{ .record_usage, .keep_reply };
    const ended_early: Command = .{ .answer_calls = .ended_early };
    const done: Command = .{ .end = .done };
    var filtered: Turn = .{};
    try expectSteps(&filtered, &to_stream ++ [_]Step{
        .{ finished(.filtered, 2), &(kept ++ [_]Command{ ended_early, .{ .notice = .filtered }, .end_step }) },
        .{ .step_ended, &.{done} },
    });
    var other: Turn = .{};
    try expectSteps(&other, &to_stream ++ [_]Step{
        .{ finished(.other, 0), &(kept ++ [_]Command{ ended_early, .{ .notice = .ended_early }, .end_step }) },
        .{ .step_ended, &.{done} },
    });
    var long: Turn = .{};
    try expectSteps(&long, &to_stream ++ [_]Step{
        .{ finished(.length, 0), &(kept ++ [_]Command{ .{ .notice = .token_limit }, .end_step }) },
        .{ .step_ended, &.{done} },
    });
    var cut: Turn = .{};
    try expectSteps(&cut, &to_stream ++ [_]Step{
        .{ finished(.length, 1), &(kept ++ [_]Command{ .{ .answer_calls = .truncated }, .end_step }) },
        .{ .step_ended, &.{ .add_events, .check_model } },
    });
}

test "consecutive truncated replies stop after max_truncations and reset after a normal reply" {
    const kept = [_]Command{ .record_usage, .keep_reply };
    const truncated_retry = kept ++ [_]Command{ .{ .answer_calls = .truncated }, .end_step };
    const truncated_stop = kept ++ [_]Command{
        .{ .answer_calls = .truncated },
        .{ .notice = .token_limit },
        .end_step,
    };

    // Truncated step followed by a normal tool step resets the truncation count.
    var resets: Turn = .{ .max_truncations = 1 };
    try expectSteps(&resets, &to_stream ++ [_]Step{
        .{ finished(.length, 1), &truncated_retry },
        .{ .step_ended, &.{ .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ finished(.tool_calls, 1), &(kept ++ [_]Command{.{ .check = 0 }}) },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &.{ .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ finished(.length, 1), &truncated_retry },
        .{ .step_ended, &.{ .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ finished(.length, 1), &truncated_stop },
        .{ .step_ended, &.{.{ .end = .done }} },
    });
    try testing.expectEqual(.done, resets.state);
}

test "a step over the limit compacts first and does not retry after a failure" {
    var turn: Turn = .{};
    const over: Event = .{ .model = .{ .ready = .{ .over_limit = true } } };
    try expectSteps(&turn, &.{
        .{ over, &.{ .record_selection, .{ .compact = .auto } } },
        .{ .{ .compacted = .failed }, &.{ .record_summary, .wait_tools } },
        .{ .tools_ready, &.{ .add_prompts, .prepare } },
        .{ .prepared, &.{.stream} },
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &.{ .add_events, .check_model } },
        .{ over, &.{ .record_selection, .wait_tools } },
    });
}

test "a request is retried after overflow compaction" {
    var turn: Turn = .{};
    const overflow: Event = .{ .streamed = .{ .failed = .{ .overflow = true } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .end_step } },
        .{ .step_ended, &.{.{ .compact = .overflow }} },
        .{ .{ .compacted = .ok }, &.{ .record_summary, .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });
}

test "compaction is allowed again on a later step after overflow compaction" {
    var turn: Turn = .{};
    const overflow: Event = .{ .streamed = .{ .failed = .{ .overflow = true } } };
    const over: Event = .{ .model = .{ .ready = .{ .over_limit = true } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .end_step } },
        .{ .step_ended, &.{.{ .compact = .overflow }} },
        .{ .{ .compacted = .ok }, &.{ .record_summary, .add_events, .check_model } },
        .{ over, &.{ .record_selection, .wait_tools } },
        .{ .tools_ready, &.{ .add_prompts, .prepare } },
        .{ .prepared, &.{.stream} },
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &.{ .add_events, .check_model } },
        .{ over, &.{ .record_selection, .{ .compact = .auto } } },
        .{ .{ .compacted = .ok }, &.{ .record_summary, .wait_tools } },
        .{ .tools_ready, &.{ .add_prompts, .prepare } },
        .{ .prepared, &.{.stream} },
        .{ overflow, &.{ .record_usage, .drop_shown, .end_step } },
        .{ .step_ended, &.{.{ .compact = .overflow }} },
    });
}

test "a failed request ends the turn with a notice" {
    var turn: Turn = .{};
    const failed: Event = .{ .streamed = .{ .failed = .{ .overflow = false } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ failed, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });
}

test "a retryable failure retries up to max_retries, resets after success, and stops on interrupt" {
    const retryable: Event = .{ .streamed = .{ .failed = .{ .overflow = false, .retryable = true } } };

    var recovers: Turn = .{ .max_retries = 2 };
    try expectSteps(&recovers, &to_stream ++ [_]Step{
        .{ retryable, &.{ .record_usage, .discard_stream, .{ .wait_retry = 1 } } },
        .{ .retried, &.{.stream} },
        .{ retryable, &.{ .record_usage, .discard_stream, .{ .wait_retry = 2 } } },
        .{ .retried, &.{.stream} },
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &.{ .add_events, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ retryable, &.{ .record_usage, .discard_stream, .{ .wait_retry = 1 } } },
        .{ .retried, &.{.stream} },
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });

    var exhausted: Turn = .{ .max_retries = 1 };
    try expectSteps(&exhausted, &to_stream ++ [_]Step{
        .{ retryable, &.{ .record_usage, .discard_stream, .{ .wait_retry = 1 } } },
        .{ .retried, &.{.stream} },
        .{ retryable, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .end_step } },
        .{ .step_ended, &.{.{ .end = .done }} },
    });

    var interrupted_wait: Turn = .{ .max_retries = 2 };
    try expectSteps(&interrupted_wait, &to_stream ++ [_]Step{
        .{ retryable, &.{ .record_usage, .discard_stream, .{ .wait_retry = 1 } } },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .retried, &.{.end_step} },
        .{ .step_ended, &.{ .record_interrupted, .{ .notice = .interrupted }, .{ .end = .done } } },
    });
}

test "an interrupt ends the turn at once when no worker runs" {
    const interrupted = [_]Command{ .record_interrupted, .{ .notice = .interrupted }, .{ .end = .done } };
    var model: Turn = .{};
    try expectSteps(&model, &.{
        .{ .{ .model = .pending }, &.{} },
        .{ .{ .interrupt = .stop }, &interrupted },
        .{ .{ .interrupt = .stop }, &.{} },
    });
}

test "an interrupt ends the turn after the worker answers" {
    const interrupted = [_]Command{ .record_interrupted, .{ .notice = .interrupted }, .{ .end = .done } };
    var tools: Turn = .{};
    try expectSteps(&tools, &.{
        .{ ready, &.{ .record_selection, .wait_tools } },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .tools_ready, &interrupted },
    });
    var compacting: Turn = .{};
    try expectSteps(&compacting, &.{
        .{ .{ .model = .{ .ready = .{ .over_limit = true } } }, &.{ .record_selection, .{ .compact = .auto } } },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .compacted = .ok }, &([_]Command{.record_summary} ++ interrupted) },
    });
    var preparing: Turn = .{};
    try expectSteps(&preparing, &to_stream[0..2].* ++ [_]Step{
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .prepared, &.{.end_step} },
        .{ .step_ended, &interrupted },
    });
    var streaming: Turn = .{};
    try expectSteps(&streaming, &to_stream ++ [_]Step{
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ finished(.tool_calls, 2), &.{ .record_usage, .drop_shown, .keep_text, .end_step } },
        .{ .step_ended, &interrupted },
    });
    var failing: Turn = .{};
    try expectSteps(&failing, &to_stream ++ [_]Step{
        .{ .{ .interrupt = .stop }, &.{} },
        .{
            .{ .streamed = .{ .failed = .{ .overflow = false } } },
            &.{ .record_usage, .drop_shown, .keep_text, .end_step },
        },
        .{ .step_ended, &interrupted },
    });
    var checking: Turn = .{};
    try expectSteps(&checking, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .checked, &.{.change} },
        .{ .{ .called = 2 }, &.{ .{ .skip_calls = 2 }, .end_step } },
        .{ .step_ended, &interrupted },
    });
    var calling: Turn = .{};
    try expectSteps(&calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{ .{ .skip_calls = 1 }, .end_step } },
        .{ .step_ended, &interrupted },
    });
    var changing: Turn = .{};
    try expectSteps(&changing, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .step_ended, &interrupted },
    });
    var ending_next: Turn = .{};
    try expectSteps(&ending_next, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.end_step} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .step_ended, &interrupted },
    });
    var ending_overflow: Turn = .{};
    const overflow: Event = .{ .streamed = .{ .failed = .{ .overflow = true } } };
    try expectSteps(&ending_overflow, &to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .end_step } },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .step_ended, &interrupted },
    });
}

test "a steer during overflow compaction starts a new step" {
    var turn: Turn = .{};
    const overflow: Event = .{ .streamed = .{ .failed = .{ .overflow = true } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .end_step } },
        .{ .step_ended, &.{.{ .compact = .overflow }} },
    });
    try testing.expect(turn.overflowed);
    var buffer: [max_commands]Command = undefined;
    var out: Commands = .initBuffer(&buffer);
    turn.handle(.{ .interrupt = .steer }, &out);
    turn.handle(.{ .compacted = .ok }, &out);
    try testing.expect(!turn.overflowed);
}

test "a steer interrupt resets abort and requests the model again without a notice" {
    const steered = [_]Command{ .reset_abort, .add_events, .check_model };
    var streaming: Turn = .{};
    try expectSteps(&streaming, &to_stream ++ [_]Step{
        .{ .{ .interrupt = .steer }, &.{} },
        .{
            .{ .streamed = .{ .failed = .{ .overflow = false } } },
            &.{ .record_usage, .drop_shown, .keep_text, .end_step },
        },
        .{ .step_ended, &steered },
    });
    var calling: Turn = .{};
    try expectSteps(&calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .{ .interrupt = .steer }, &.{} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{ .{ .skip_calls = 1 }, .end_step } },
        .{ .step_ended, &steered },
    });
    var finishing: Turn = .{};
    try expectSteps(&finishing, &to_stream ++ [_]Step{
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .end_step } },
        .{ .{ .interrupt = .steer }, &.{} },
        .{ .step_ended, &steered },
    });
    // A stop interrupt overrides an in-flight steer interrupt.
    var escalated: Turn = .{};
    try expectSteps(&escalated, &to_stream ++ [_]Step{
        .{ .{ .interrupt = .steer }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{
            .{ .streamed = .{ .failed = .{ .overflow = false } } },
            &.{ .record_usage, .drop_shown, .keep_text, .end_step },
        },
        .{ .step_ended, &.{ .record_interrupted, .{ .notice = .interrupted }, .{ .end = .done } } },
    });
}

test "out of memory ends the turn and drops the calls shown during the stream" {
    var stream: Turn = .{};
    try expectSteps(&stream, &to_stream ++ [_]Step{
        .{ .{ .streamed = .out_of_memory }, &.{ .record_usage, .drop_shown, .{ .end = .out_of_memory } } },
    });
    // The stream did not start, so the shown calls belong to the last reply.
    var streaming: Turn = .{};
    try expectSteps(&streaming, &to_stream ++ [_]Step{
        .{ .out_of_memory, &.{.{ .end = .out_of_memory }} },
    });
    var calling: Turn = .{};
    try expectSteps(&calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 2), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .out_of_memory, &.{ .drop_shown, .{ .end = .out_of_memory } } },
    });
    var mid_calling: Turn = .{};
    try expectSteps(&mid_calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 2), &.{ .record_usage, .keep_reply, .{ .check = 0 } } },
        .{ .checked, &.{.call} },
        .{ .ran, &.{.change} },
        .{ .{ .called = 1 }, &.{.{ .check = 1 }} },
        .{ .out_of_memory, &.{.{ .end = .out_of_memory }} },
    });
    var waiting: Turn = .{};
    try expectSteps(&waiting, &.{
        .{ .out_of_memory, &.{.{ .end = .out_of_memory }} },
    });
    var ending: Turn = .{};
    try expectSteps(&ending, &to_stream ++ [_]Step{
        .{ finished(.filtered, 1), &.{
            .record_usage,
            .keep_reply,
            .{ .answer_calls = .ended_early },
            .{ .notice = .filtered },
            .end_step,
        } },
        .{ .out_of_memory, &.{ .drop_shown, .{ .end = .out_of_memory } } },
    });
}

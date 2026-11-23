//! One conversation turn. It sends requests to the model and runs the calls
//! in each reply, until the model replies without calls.
//!
//! A turn only decides. It takes events and gives commands. The loop runs
//! the commands and answers with events. When a command fails for lack of
//! memory, the loop skips the commands after it and gives the turn
//! `out_of_memory`.

const std = @import("std");

const provider = @import("../provider.zig");

const assert = std.debug.assert;

const Turn = @This();

state: State = .waiting_model,
/// Set on user interrupt; the turn finishes after the active worker replies.
interrupted: bool = false,
/// Set after emitting `.keep_reply` until the next non-OOM event so OOM in
/// `keep_reply` still drops shown calls.
unkept_reply: bool = false,
/// Compactions already attempted or failed during this turn.
spent: std.EnumSet(Compaction) = .empty,
compacting: Compaction = .auto,
calls: u32 = 0,
/// Index of the first unfinished call.
next: u32 = 0,

/// The largest number of commands for one event.
pub const max_commands = 8;

pub const Commands = std.ArrayList(Command);

pub const State = enum {
    /// Waits for the selected model's catalog.
    waiting_model,
    /// Waits for the conversation summary.
    compacting,
    /// Waits while servers connect and list their tools.
    waiting_tools,
    /// Waits for the `before_request` hooks.
    preparing,
    /// Waits until the provider stream ends.
    streaming,
    /// Waits for the reply's calls, in order.
    calling,
    done,
};

pub const Compaction = enum {
    /// The conversation passed the model's limit.
    auto,
    /// The provider refused the request as too long.
    overflow,
    /// The user asked for it. Only the owner gives it, outside a turn.
    manual,
};

pub const Event = union(enum) {
    /// Answer to `check_model` or later catalog news about a pending model.
    model: Model,
    compacted: enum { ok, failed },
    /// Tools are ready or the wait timed out.
    tools_ready,
    prepared,
    streamed: Streamed,
    /// Number of calls finished. Zero if interrupted before starting.
    called: u32,
    interrupt,
    out_of_memory,
};

pub const Model = union(enum) {
    ready: struct { over_limit: bool },
    pending,
    /// The prompt's model is not in the catalog.
    unavailable,
};

pub const Streamed = union(enum) {
    failed: struct { overflow: bool },
    out_of_memory,
    finished: struct {
        reason: provider.Finish,
        calls: u32,
        /// Events came during the request. They wait for an answer.
        wakes: bool,
    },
};

pub const Command = union(enum) {
    /// Adds waiting events to the history.
    take_wakes,
    /// Answers with `model`.
    check_model,
    /// Writes the selection to the journal when it changed.
    record_selection,
    /// Answers with `compacted`.
    compact: Compaction,
    /// Records the summary's usage, and the summary when it came.
    record_summary,
    /// Cancels the state's worker. Its answer still comes.
    cancel,
    /// Answers with `tools_ready`.
    wait_tools,
    /// Adds the user's steered prompts to the history.
    take_prompts,
    /// Runs the `before_request` hooks. Answers with `prepared`.
    prepare,
    /// Sends the request. Answers with `streamed`.
    stream,
    record_usage,
    /// Marks each call shown during the stream as not run.
    drop_shown,
    /// Adds the reply to the history and the journal.
    keep_reply,
    /// Gives each of the reply's calls this result.
    answer_calls: Unrun,
    /// Runs the call at this index. Consecutive concurrency-safe calls run together.
    /// Answers with `called`.
    call: u32,
    /// Gives the calls from this index on "not run: aborted by user".
    skip_calls: u32,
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

pub const Outcome = enum { done, out_of_memory };

/// Starts the turn. Give `out` room for `max_commands`.
pub fn begin(self: *Turn, out: *Commands) void {
    assert(self.state == .waiting_model);
    self.ask(out);
}

/// Processes `event` and appends resulting commands to `out` (capacity
/// `max_commands`). After `end`, only `interrupt` and `out_of_memory` are valid.
pub fn handle(self: *Turn, event: Event, out: *Commands) void {
    assert(self.state != .done or event == .interrupt or event == .out_of_memory);
    if (event != .out_of_memory) self.unkept_reply = false;
    switch (event) {
        .interrupt => self.interrupt(out),
        .out_of_memory => self.fail(out),
        .model => |model| self.modelKnown(model, out),
        .compacted => |result| self.compacted(result, out),
        .tools_ready => {
            assert(self.state == .waiting_tools);
            self.state = .preparing;
            give(out, .take_prompts);
            give(out, .prepare);
        },
        .prepared => {
            assert(self.state == .preparing);
            if (self.interrupted) return self.stop(out);
            self.state = .streaming;
            give(out, .stream);
        },
        .streamed => |streamed| self.streamEnded(streamed, out),
        .called => |count| self.callsEnded(count, out),
    }
}

fn ask(self: *Turn, out: *Commands) void {
    self.state = .waiting_model;
    give(out, .take_wakes);
    give(out, .check_model);
}

fn interrupt(self: *Turn, out: *Commands) void {
    if (self.state == .done) return;
    if (self.interrupted) return;
    self.interrupted = true;
    switch (self.state) {
        .waiting_model, .waiting_tools => self.stop(out),
        .compacting, .preparing, .streaming, .calling => give(out, .cancel),
        .done => unreachable,
    }
}

fn fail(self: *Turn, out: *Commands) void {
    switch (self.state) {
        .waiting_model, .waiting_tools, .done => {},
        .compacting, .preparing, .streaming, .calling => if (!self.interrupted) give(out, .cancel),
    }
    if (self.state == .streaming or self.unkept_reply) give(out, .drop_shown);
    self.unkept_reply = false;
    self.finish(.out_of_memory, out);
}

fn modelKnown(self: *Turn, model: Model, out: *Commands) void {
    assert(self.state == .waiting_model);
    switch (model) {
        .pending => {},
        .unavailable => {
            give(out, .{ .notice = .model_unavailable });
            self.finish(.done, out);
        },
        .ready => |known| {
            give(out, .record_selection);
            if (known.over_limit and !self.spent.contains(.auto)) {
                self.compact(.auto, out);
            } else {
                self.waitTools(out);
            }
        },
    }
}

fn compact(self: *Turn, why: Compaction, out: *Commands) void {
    self.state = .compacting;
    self.compacting = why;
    give(out, .{ .compact = why });
}

fn compacted(self: *Turn, result: @FieldType(Event, "compacted"), out: *Commands) void {
    assert(self.state == .compacting);
    // A failed or interrupted summary request was billed too.
    give(out, .record_summary);
    if (self.interrupted) return self.stop(out);
    switch (self.compacting) {
        .auto => {
            if (result == .failed) self.spent.insert(.auto);
            self.waitTools(out);
        },
        .overflow => switch (result) {
            .ok => {
                // Skip auto compaction on the retry so a still-large context does not compact twice.
                self.spent.insert(.auto);
                self.ask(out);
            },
            .failed => self.finish(.done, out),
        },
        .manual => unreachable,
    }
}

fn waitTools(self: *Turn, out: *Commands) void {
    self.state = .waiting_tools;
    give(out, .wait_tools);
}

fn streamEnded(self: *Turn, streamed: Streamed, out: *Commands) void {
    assert(self.state == .streaming);
    // Failed and interrupted requests still incur billing.
    give(out, .record_usage);
    switch (streamed) {
        .out_of_memory => {
            give(out, .drop_shown);
            self.finish(.out_of_memory, out);
        },
        .failed => |failed| {
            give(out, .drop_shown);
            if (self.interrupted) return self.stop(out);
            give(out, .{ .notice = .provider_error });
            if (failed.overflow and !self.spent.contains(.overflow)) {
                self.spent.insert(.overflow);
                return self.compact(.overflow, out);
            }
            self.finish(.done, out);
        },
        .finished => |reply| {
            // A partial reply can hold incomplete calls.
            if (self.interrupted) {
                give(out, .drop_shown);
                return self.stop(out);
            }
            self.unkept_reply = true;
            give(out, .keep_reply);
            self.replied(reply, out);
        },
    }
}

fn replied(self: *Turn, reply: @FieldType(Streamed, "finished"), out: *Commands) void {
    switch (reply.reason) {
        .filtered, .other => {
            give(out, .{ .answer_calls = .ended_early });
            give(out, .{ .notice = if (reply.reason == .filtered) .filtered else .ended_early });
            return self.finish(.done, out);
        },
        .stop, .length, .tool_calls => {},
    }
    if (reply.calls == 0) {
        if (reply.reason == .length) give(out, .{ .notice = .token_limit });
        if (reply.wakes) return self.ask(out);
        return self.finish(.done, out);
    }
    if (reply.reason == .length) {
        give(out, .{ .answer_calls = .truncated });
        return self.ask(out);
    }
    self.state = .calling;
    self.calls = reply.calls;
    self.next = 0;
    give(out, .{ .call = 0 });
}

fn callsEnded(self: *Turn, count: u32, out: *Commands) void {
    assert(self.state == .calling);
    assert(count > 0 or self.interrupted);
    assert(self.next + count <= self.calls);
    self.next += count;
    if (self.interrupted) {
        if (self.next < self.calls) give(out, .{ .skip_calls = self.next });
        return self.stop(out);
    }
    if (self.next < self.calls) return give(out, .{ .call = self.next });
    self.ask(out);
}

fn stop(self: *Turn, out: *Commands) void {
    give(out, .{ .notice = .interrupted });
    self.finish(.done, out);
}

fn finish(self: *Turn, outcome: Outcome, out: *Commands) void {
    self.state = .done;
    give(out, .{ .end = outcome });
}

fn give(out: *Commands, command: Command) void {
    out.appendAssumeCapacity(command);
}

const testing = std.testing;

const Step = struct { Event, []const Command };

/// Begins a turn and gives it each event, checking the commands for each.
fn expectSteps(turn: *Turn, steps: []const Step) !void {
    var buffer: [max_commands]Command = undefined;
    var out: Commands = .initBuffer(&buffer);
    turn.begin(&out);
    try testing.expectEqualDeep(@as([]const Command, &.{ .take_wakes, .check_model }), out.items);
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
    .{ .tools_ready, &.{ .take_prompts, .prepare } },
    .{ .prepared, &.{.stream} },
};

fn finished(reason: provider.Finish, calls: u32) Event {
    return .{ .streamed = .{ .finished = .{ .reason = reason, .calls = calls, .wakes = false } } };
}

test "a reply without calls ends the turn" {
    var turn: Turn = .{};
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .{ .end = .done } } },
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

test "a reply's calls run in order, then the turn asks again" {
    var turn: Turn = .{};
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .{ .called = 2 }, &.{.{ .call = 2 }} },
        .{ .{ .called = 1 }, &.{ .take_wakes, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ finished(.stop, 0), &.{ .record_usage, .keep_reply, .{ .end = .done } } },
    });
}

test "events during a reply without calls get their own reply" {
    var turn: Turn = .{};
    const woken: Event = .{ .streamed = .{ .finished = .{ .reason = .stop, .calls = 0, .wakes = true } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ woken, &.{ .record_usage, .keep_reply, .take_wakes, .check_model } },
    });
}

test "calls get a result when the reply ends early or reaches the token limit" {
    const kept = [_]Command{ .record_usage, .keep_reply };
    const ended_early: Command = .{ .answer_calls = .ended_early };
    const done: Command = .{ .end = .done };
    var filtered: Turn = .{};
    try expectSteps(&filtered, &to_stream ++ [_]Step{
        .{ finished(.filtered, 2), &(kept ++ [_]Command{ ended_early, .{ .notice = .filtered }, done }) },
    });
    var other: Turn = .{};
    try expectSteps(&other, &to_stream ++ [_]Step{
        .{ finished(.other, 0), &(kept ++ [_]Command{ ended_early, .{ .notice = .ended_early }, done }) },
    });
    var long: Turn = .{};
    try expectSteps(&long, &to_stream ++ [_]Step{
        .{ finished(.length, 0), &(kept ++ [_]Command{ .{ .notice = .token_limit }, done }) },
    });
    var cut: Turn = .{};
    try expectSteps(&cut, &to_stream ++ [_]Step{
        .{ finished(.length, 1), &(kept ++ [_]Command{ .{ .answer_calls = .truncated }, .take_wakes, .check_model }) },
    });
}

test "a turn over the limit compacts first and does not retry after a failure" {
    var turn: Turn = .{};
    const over: Event = .{ .model = .{ .ready = .{ .over_limit = true } } };
    try expectSteps(&turn, &.{
        .{ over, &.{ .record_selection, .{ .compact = .auto } } },
        .{ .{ .compacted = .failed }, &.{ .record_summary, .wait_tools } },
        .{ .tools_ready, &.{ .take_prompts, .prepare } },
        .{ .prepared, &.{.stream} },
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .{ .called = 1 }, &.{ .take_wakes, .check_model } },
        .{ over, &.{ .record_selection, .wait_tools } },
    });
}

test "a too-long request compacts once and asks again" {
    var turn: Turn = .{};
    const overflow: Event = .{ .streamed = .{ .failed = .{ .overflow = true } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .{ .compact = .overflow } } },
        .{ .{ .compacted = .ok }, &.{ .record_summary, .take_wakes, .check_model } },
    } ++ to_stream ++ [_]Step{
        .{ overflow, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .{ .end = .done } } },
    });
}

test "a failed request ends the turn with a notice" {
    var turn: Turn = .{};
    const failed: Event = .{ .streamed = .{ .failed = .{ .overflow = false } } };
    try expectSteps(&turn, &to_stream ++ [_]Step{
        .{ failed, &.{ .record_usage, .drop_shown, .{ .notice = .provider_error }, .{ .end = .done } } },
    });
}

test "an interrupt ends the turn at once when no worker runs" {
    const interrupted = [_]Command{ .{ .notice = .interrupted }, .{ .end = .done } };
    var model: Turn = .{};
    try expectSteps(&model, &.{
        .{ .{ .model = .pending }, &.{} },
        .{ .interrupt, &interrupted },
        .{ .interrupt, &.{} },
    });
    var tools: Turn = .{};
    try expectSteps(&tools, &.{
        .{ ready, &.{ .record_selection, .wait_tools } },
        .{ .interrupt, &interrupted },
    });
}

test "an interrupt cancels the worker and ends the turn once the worker ended" {
    const interrupted = [_]Command{ .{ .notice = .interrupted }, .{ .end = .done } };
    var compacting: Turn = .{};
    try expectSteps(&compacting, &.{
        .{ .{ .model = .{ .ready = .{ .over_limit = true } } }, &.{ .record_selection, .{ .compact = .auto } } },
        .{ .interrupt, &.{.cancel} },
        .{ .{ .compacted = .ok }, &([_]Command{.record_summary} ++ interrupted) },
    });
    var preparing: Turn = .{};
    try expectSteps(&preparing, &to_stream[0..2].* ++ [_]Step{
        .{ .interrupt, &.{.cancel} },
        .{ .prepared, &interrupted },
    });
    var streaming: Turn = .{};
    try expectSteps(&streaming, &to_stream ++ [_]Step{
        .{ .interrupt, &.{.cancel} },
        .{ .interrupt, &.{} },
        .{ finished(.tool_calls, 2), &([_]Command{ .record_usage, .drop_shown } ++ interrupted) },
    });
    var calling: Turn = .{};
    try expectSteps(&calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 3), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .interrupt, &.{.cancel} },
        .{ .{ .called = 1 }, &([_]Command{.{ .skip_calls = 1 }} ++ interrupted) },
    });
    var last: Turn = .{};
    try expectSteps(&last, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 1), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .interrupt, &.{.cancel} },
        .{ .{ .called = 1 }, &interrupted },
    });
    var unstarted: Turn = .{};
    try expectSteps(&unstarted, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 2), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .interrupt, &.{.cancel} },
        .{ .{ .called = 0 }, &([_]Command{.{ .skip_calls = 0 }} ++ interrupted) },
    });
}

test "out of memory ends the turn and drops the calls shown during the stream" {
    var stream: Turn = .{};
    try expectSteps(&stream, &to_stream ++ [_]Step{
        .{ .{ .streamed = .out_of_memory }, &.{ .record_usage, .drop_shown, .{ .end = .out_of_memory } } },
    });
    var streaming: Turn = .{};
    try expectSteps(&streaming, &to_stream ++ [_]Step{
        .{ .out_of_memory, &.{ .cancel, .drop_shown, .{ .end = .out_of_memory } } },
    });
    var calling: Turn = .{};
    try expectSteps(&calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 2), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .out_of_memory, &.{ .cancel, .drop_shown, .{ .end = .out_of_memory } } },
    });
    var mid_calling: Turn = .{};
    try expectSteps(&mid_calling, &to_stream ++ [_]Step{
        .{ finished(.tool_calls, 2), &.{ .record_usage, .keep_reply, .{ .call = 0 } } },
        .{ .{ .called = 1 }, &.{.{ .call = 1 }} },
        .{ .out_of_memory, &.{ .cancel, .{ .end = .out_of_memory } } },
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
            .{ .end = .done },
        } },
        .{ .out_of_memory, &.{ .drop_shown, .{ .end = .out_of_memory } } },
    });
}

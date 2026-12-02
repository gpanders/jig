//! One agent, from its start to its end, across its runs. It starts a run
//! for the input that waits, with the run hooks around it. It ends once it
//! is idle and its child agents ended.
//!
//! An agent only decides, as a run does. It receives events and returns
//! commands. It counts the input that waits. The loop holds the input.

const std = @import("std");

const Run = @import("Run.zig");

const assert = std.debug.assert;

const Agent = @This();

state: State = .idle,
/// Prompts that wait for the next request.
queued: u32 = 0,
/// Events that wait for the next request.
events: u32 = 0,
/// How many times in a row `before_run_end` hooks continued the run.
continues: u8 = 0,
/// Child agents that it started and that did not end.
children: u32 = 0,
/// Whether background jobs started by this agent still run (refreshed by Loop).
has_jobs: bool = false,
/// The user interrupted the current run.
interrupted: bool = false,
/// The user interrupted the last run, so events wait for the next prompt.
waiting_for_user: bool = false,
/// The core stops. No run starts again.
stopping: bool = false,
/// A restart is latched. No new turn or run starts until restart clears or execs.
pausing: bool = false,
/// The current run paused mid-flight for a restart and should resume after exec.
paused_for_restart: bool = false,
/// The last run ended for lack of memory.
out_of_memory: bool = false,
/// Maximum automatic retries per request, for each run.
max_retries: u8 = 3,

/// How many times in a row `before_run_end` hooks may continue a run.
pub const max_continues = 8;

/// The largest number of commands for one event.
pub const max_commands = Run.max_commands + 4;

pub const Commands = std.ArrayList(Command);

pub const State = union(enum) {
    /// No run runs. Child agents that it started still run.
    idle,
    /// Waits for the `run_start` hooks.
    starting,
    running: Run,
    /// Waits for the `before_run_end` hooks.
    before_end,
    /// Waits for the `run_end` hooks.
    ending,
    /// No run runs and no child agent that it started runs.
    ended,
};

pub const Hooks = enum { start, before_end, end };

pub const Event = union(enum) {
    /// The user queued this many prompts.
    prompted: u32,
    /// An event waits for its model.
    event_added,
    hooks_ran: union(Hooks) {
        start,
        /// The hooks gave this many prompts. The loop holds them until
        /// `show_prompts`, and frees them when the answer has none.
        before_end: u32,
        end,
    },
    /// For the run.
    run: Run.Event,
    child_started,
    child_ended,
    /// The loop interrupted the agent (`.stop` to end, `.steer` to redirect).
    interrupt: Run.Interrupt,
    /// The loop set the agent's latch and dropped its queued prompts.
    stop,
    /// Latch a restart so the current run pauses at the next safe turn boundary.
    pause_for_restart,
    /// Start a run on existing journal history without a new user prompt.
    resume_run,
    /// `take_input` failed for lack of memory. The loop skipped the commands
    /// after it.
    out_of_memory,
};

pub const Command = union(enum) {
    /// Runs the hooks on a worker. Answers with `hooks_ran`.
    run_hooks: Hooks,
    /// Adds the events that wait, then the prompts that wait, to the history.
    /// The prompts of `before_run_end` hooks come before the queued prompts.
    take_input,
    /// For the run.
    run: Run.Command,
    /// Gives the queued prompts back to the user.
    return_prompts,
    /// Shows the prompts of `before_run_end` hooks to the user and keeps
    /// them for `take_input`.
    show_prompts,
    notice: Problem,
    /// Tells the agent that started it that it ended. A tree change.
    notify_parent: Reply,
    /// Takes it out of its tree. The tree keeps its root. A tree change.
    remove,
};

pub const Problem = enum {
    /// "before_run_end hooks continued a run 8 times in a row, so it ends"
    continue_limit,
    interrupted,
    out_of_memory,
};

/// Reply delivered to the parent agent when this child agent ends.
pub const Reply = enum {
    /// Its last reply.
    last_reply,
    /// Its last reply, and that it ended for lack of memory.
    out_of_memory,
    /// Nothing, because the core stops.
    none,
};

/// Whether a run or its hooks run.
pub fn busy(self: *const Agent) bool {
    return switch (self.state) {
        .idle, .ended => false,
        .starting, .running, .before_end, .ending => true,
    };
}

/// Processes `event` and appends resulting commands to `out` (capacity
/// `max_commands`).
pub fn handle(self: *Agent, event: Event, out: *Commands) void {
    switch (event) {
        .prompted => |count| {
            assert(!self.stopping);
            self.queued += count;
            self.waiting_for_user = false;
            self.out_of_memory = false;
            if (!self.busy()) self.start(out);
        },
        .event_added => {
            self.events += 1;
            if (!self.busy()) {
                if (self.hasInput()) return self.start(out);
                if (self.state == .idle and self.children == 0 and !self.has_jobs) self.end(out);
            }
        },
        .hooks_ran => |hooks| switch (hooks) {
            .start => {
                assert(self.state == .starting);
                if (self.interrupted or self.stopping) {
                    out.appendAssumeCapacity(.{ .notice = .interrupted });
                    return self.runEndHooks(out);
                }
                if (self.pausing) {
                    self.paused_for_restart = true;
                    self.state = .idle;
                    return;
                }
                self.begin(false, out);
            },
            .before_end => |count| self.continueWith(count, out),
            .end => {
                assert(self.state == .ending);
                self.settle(out);
            },
        },
        .run => |run_event| self.forward(run_event, out),
        .child_started => {
            if (self.state == .ended) self.state = .idle;
            self.children += 1;
        },
        .child_ended => {
            assert(self.children > 0);
            self.children -= 1;
            if (self.state != .idle) return;
            if (self.hasInput()) return self.start(out);
            if (self.children == 0 and (self.stopping or !self.has_jobs)) self.end(out);
        },
        .interrupt => |kind| self.interrupt(kind, out),
        .stop => {
            self.stopping = true;
            self.queued = 0;
            self.interrupt(.stop, out);
        },
        .pause_for_restart => {
            self.pausing = true;
            if (self.state == .running) self.forward(.pause_at_turn_end, out);
        },
        .resume_run => {
            if (self.state == .idle and self.mayRunAgain()) {
                self.waiting_for_user = false;
                self.out_of_memory = false;
                self.start(out);
            }
        },
        .out_of_memory => switch (self.state) {
            .starting => {
                self.out_of_memory = true;
                out.appendAssumeCapacity(.{ .notice = .out_of_memory });
                self.runEndHooks(out);
            },
            .running => self.forward(.out_of_memory, out),
            else => unreachable,
        },
    }
}

/// Whether the input that waits may start a run.
fn mayRunAgain(self: *const Agent) bool {
    return !self.stopping and !self.pausing and !self.interrupted and !self.out_of_memory;
}

fn hasInput(self: *const Agent) bool {
    if (!self.mayRunAgain()) return false;
    return self.queued > 0 or (self.events > 0 and !self.waiting_for_user);
}

/// Starts a run with the input that waits, then runs the `run_start` hooks.
fn start(self: *Agent, out: *Commands) void {
    self.continues = 0;
    self.state = .starting;
    out.appendAssumeCapacity(.take_input);
    self.tookPrompts();
    self.events = 0;
    out.appendAssumeCapacity(.{ .run_hooks = .start });
}

/// Starts a run, optionally taking queued input first.
fn begin(self: *Agent, take: bool, out: *Commands) void {
    self.state = .{ .running = .{ .max_retries = self.max_retries } };
    if (take) {
        out.appendAssumeCapacity(.take_input);
        self.tookPrompts();
        self.events = 0;
    }
    self.forwardRun(null, out);
}

fn tookPrompts(self: *Agent) void {
    if (self.queued == 0) return;
    self.queued = 0;
    self.continues = 0;
}

fn forward(self: *Agent, run_event: Run.Event, out: *Commands) void {
    assert(self.state == .running);
    if (run_event == .interrupt and run_event.interrupt == .stop) self.interrupted = true;
    self.forwardRun(run_event, out);
}

/// Sends `run_event` to the run, or begins the run when it is null.
fn forwardRun(self: *Agent, run_event: ?Run.Event, out: *Commands) void {
    const run = &self.state.running;
    var buffer: [Run.max_commands]Run.Command = undefined;
    var commands: Run.Commands = .initBuffer(&buffer);
    if (run_event) |given| run.handle(given, &commands) else run.begin(&commands);
    for (commands.items) |command| {
        switch (command) {
            .add_events => self.events = 0,
            .add_prompts => if (!self.interrupted) self.tookPrompts(),
            else => {},
        }
        out.appendAssumeCapacity(.{ .run = command });
    }
    if (run.state != .done) return;
    self.runEnded(commands.items[commands.items.len - 1].end, out);
}

/// Goes on after the run ended with `outcome`.
fn runEnded(self: *Agent, outcome: Run.Outcome, out: *Commands) void {
    if (outcome == .paused) {
        self.paused_for_restart = true;
        self.state = .idle;
        return;
    }
    if (outcome == .out_of_memory) {
        self.out_of_memory = true;
        out.appendAssumeCapacity(.{ .notice = .out_of_memory });
    }
    if (self.hasInput()) return self.begin(true, out);
    if (self.mayRunAgain()) {
        if (self.continues < max_continues) {
            self.state = .before_end;
            return out.appendAssumeCapacity(.{ .run_hooks = .before_end });
        }
        out.appendAssumeCapacity(.{ .notice = .continue_limit });
    }
    self.runEndHooks(out);
}

/// Continues the run with the `count` prompts of `before_run_end` hooks, or
/// with the input that waits. Ends the run when there is none.
fn continueWith(self: *Agent, count: u32, out: *Commands) void {
    assert(self.state == .before_end);
    if (count > 0 and self.mayRunAgain()) {
        self.continues += 1;
        out.appendAssumeCapacity(.show_prompts);
        return self.begin(true, out);
    }
    if (self.hasInput()) return self.begin(true, out);
    self.runEndHooks(out);
}

fn runEndHooks(self: *Agent, out: *Commands) void {
    self.state = .ending;
    out.appendAssumeCapacity(.{ .run_hooks = .end });
}

/// Starts a run for the input that waits, or leaves the agent idle.
fn settle(self: *Agent, out: *Commands) void {
    const stopped = self.interrupted or self.stopping;
    if (self.interrupted or self.out_of_memory) {
        if (!self.pausing) {
            if (self.queued > 0) out.appendAssumeCapacity(.return_prompts);
            self.queued = 0;
        }
        self.waiting_for_user = true;
    }
    self.interrupted = false;
    if (self.hasInput()) return self.start(out);
    self.state = .idle;
    if (self.children == 0 and (stopped or !self.has_jobs)) self.end(out);
}

fn end(self: *Agent, out: *Commands) void {
    assert(self.state == .idle);
    assert(self.children == 0);
    self.state = .ended;
    const reply: Reply = if (self.stopping) .none else if (self.out_of_memory) .out_of_memory else .last_reply;
    out.appendAssumeCapacity(.{ .notify_parent = reply });
    out.appendAssumeCapacity(.remove);
}

fn interrupt(self: *Agent, kind: Run.Interrupt, out: *Commands) void {
    switch (kind) {
        .stop => switch (self.state) {
            .idle => if (self.children == 0 and (self.has_jobs or self.stopping)) {
                self.has_jobs = false;
                self.end(out);
            },
            .ended => {},
            .running => self.forward(.{ .interrupt = .stop }, out),
            .starting, .before_end, .ending => self.interrupted = true,
        },
        .steer => switch (self.state) {
            .running => self.forward(.{ .interrupt = .steer }, out),
            .idle, .starting, .before_end, .ending, .ended => {},
        },
    }
}

const testing = std.testing;

const Step = struct { Event, []const Command };

fn expectSteps(agent: *Agent, steps: []const Step) !void {
    var buffer: [max_commands]Command = undefined;
    var out: Commands = .initBuffer(&buffer);
    for (steps) |step| {
        out.clearRetainingCapacity();
        agent.handle(step[0], &out);
        try testing.expectEqualDeep(step[1], out.items);
    }
}

const started = [_]Command{ .take_input, .{ .run_hooks = .start } };
const begun_first = [_]Command{ .{ .run = .add_events }, .{ .run = .check_model } };
const begun = [_]Command{ .take_input, .{ .run = .add_events }, .{ .run = .check_model } };
const ended = [_]Command{ .{ .notify_parent = .last_reply }, .remove };
const unavailable: Event = .{ .run = .{ .model = .unavailable } };
const run_unavailable = [_]Command{ .{ .run = .{ .notice = .model_unavailable } }, .{ .run = .{ .end = .done } } };

/// The steps from a prompt to a streaming request.
const to_stream = [_]Step{
    .{ .{ .prompted = 1 }, &started },
    .{ .{ .hooks_ran = .start }, &begun_first },
    .{
        .{ .run = .{ .model = .{ .ready = .{ .over_limit = false } } } },
        &.{ .{ .run = .record_selection }, .{ .run = .wait_tools } },
    },
    .{ .{ .run = .tools_ready }, &.{ .{ .run = .add_prompts }, .{ .run = .prepare } } },
    .{ .{ .run = .prepared }, &.{.{ .run = .stream }} },
};

const finished: Event = .{ .run = .{ .streamed = .{ .finished = .{
    .reason = .stop,
    .calls = 0,
    .events_pending = false,
} } } };
const kept = [_]Command{ .{ .run = .record_usage }, .{ .run = .keep_reply }, .{ .run = .end_turn } };

test "prompts during a run wait and start the next run without the run_end hooks" {
    var agent: Agent = .{};
    try expectSteps(&agent, &to_stream ++ [_]Step{
        .{ .{ .prompted = 2 }, &.{} },
        .{ finished, &kept },
        .{ .{ .run = .turn_ended }, &([_]Command{.{ .run = .{ .end = .done } }} ++ begun) },
    });
    try testing.expectEqual(0, agent.queued);
    try expectSteps(&agent, &.{
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &ended },
    });
    try testing.expect(!agent.busy());
}

test "before_run_end prompts continue a run at most max_continues times in a row" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
    });
    for (0..max_continues) |_| try expectSteps(&agent, &.{
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 1 } }, &([_]Command{.show_prompts} ++ begun) },
    });
    try expectSteps(&agent, &.{
        .{ unavailable, &(run_unavailable ++ [_]Command{ .{ .notice = .continue_limit }, .{ .run_hooks = .end } }) },
        .{ .{ .hooks_ran = .end }, &ended },
    });

    var prompted: Agent = .{ .continues = max_continues };
    try expectSteps(&prompted, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
    });
}

test "an interrupt ends the run or its hooks and gives the queued prompts back" {
    var idle: Agent = .{};
    try expectSteps(&idle, &.{.{ .{ .interrupt = .stop }, &.{} }});
    try testing.expect(!idle.interrupted);

    var starting: Agent = .{};
    try expectSteps(&starting, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .start }, &.{ .{ .notice = .interrupted }, .{ .run_hooks = .end } } },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ ended) },
    });

    var running: Agent = .{};
    try expectSteps(&running, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .run = .{ .model = .pending } }, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .run = .record_interrupted },
                .{ .run = .{ .notice = .interrupted } },
                .{ .run = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ ended) },
    });

    var before_end: Agent = .{};
    try expectSteps(&before_end, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .{ .before_end = 2 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &ended },
    });

    var ending: Agent = .{};
    try expectSteps(&ending, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ ended) },
    });
}

test "a steer interrupt continues the same run without ending hooks or a notice" {
    var running: Agent = .{};
    try expectSteps(&running, &to_stream ++ [_]Step{
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .steer }, &.{} },
        .{
            .{ .run = .{ .streamed = .{ .failed = .{ .overflow = false } } } },
            &.{
                .{ .run = .record_usage },
                .{ .run = .drop_shown },
                .{ .run = .keep_text },
                .{ .run = .end_turn },
            },
        },
        .{
            .{ .run = .turn_ended },
            &.{ .{ .run = .reset_abort }, .{ .run = .add_events }, .{ .run = .check_model } },
        },
    });
    try testing.expect(!running.interrupted);
    try testing.expectEqual(@as(u32, 1), running.queued);
}

test "an event wakes an idle agent, but not one that waits for the user" {
    var awake: Agent = .{};
    try expectSteps(&awake, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .child_started, &.{} },
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &.{} },
        .{ .event_added, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
    });
    try testing.expectEqual(0, awake.events);

    var waiting: Agent = .{};
    try expectSteps(&waiting, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .child_started, &.{} },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .run = .record_interrupted },
                .{ .run = .{ .notice = .interrupted } },
                .{ .run = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &.{} },
        .{ .event_added, &.{} },
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
    });
    try testing.expectEqual(0, waiting.events);
}

test "an idle agent with child agents ends once the last one ends" {
    var silent: Agent = .{};
    try expectSteps(&silent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .child_started, &.{} },
        .{ .child_started, &.{} },
        .{ unavailable, &(run_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &.{} },
        .{ .child_ended, &.{} },
        .{ .child_ended, &ended },
    });
    try testing.expectEqual(.ended, silent.state);
}

test "out of memory ends the run, and the agent ends and says so" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .event_added, &.{} },
        .{
            .out_of_memory,
            &.{ .{ .run = .{ .end = .out_of_memory } }, .{ .notice = .out_of_memory }, .{ .run_hooks = .end } },
        },
        .{
            .{ .hooks_ran = .end },
            &.{ .return_prompts, .{ .notify_parent = .out_of_memory }, .remove },
        },
    });
}

test "stop ends the run, and the agent ends without a reply" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .prompted = 1 }, &.{} },
        .{
            .stop,
            &.{
                .{ .run = .record_interrupted },
                .{ .run = .{ .notice = .interrupted } },
                .{ .run = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &.{ .{ .notify_parent = .none }, .remove } },
    });
}

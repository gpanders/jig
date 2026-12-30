//! One agent across its turns. It starts a turn for pending input, with the turn
//! hooks around it. It is quiescent when all of these hold:
//!
//! - No turn or compaction is active.
//! - No input can start a turn.
//! - No background jobs run.
//! - No restart or resume holds it.
//!
//! An agent only decides, as a turn does. It receives events and returns
//! commands. It counts the input that waits. The loop holds the input.

const std = @import("std");
const assert = std.debug.assert;

const Turn = @import("Turn.zig");

const Agent = @This();

state: State = .idle,
/// Prompts that wait for the next request.
queued: u32 = 0,
/// Events that wait for the next request.
events: u32 = 0,
/// How many times in a row `before_turn_end` hooks continued the turn.
continues: u8 = 0,
/// Whether background jobs started by this agent still run.
has_jobs: bool = false,
/// Input waits without starting a turn.
held: bool = false,
/// A compaction outside a turn is active.
compacting: bool = false,
/// The agent waits for startup to decide whether it resumes its last turn.
resume_pending: bool = false,
/// Whether the agent was quiescent after the last `handle`.
reported_quiescent: bool = true,
/// The user interrupted the current turn.
interrupted: bool = false,
/// The user interrupted the last turn, so events wait for the next prompt.
waiting_for_user: bool = false,
/// The agent is stopping. No new turn starts until it becomes quiescent.
stopping: bool = false,
/// Waiting to emit `stop_jobs` after `.stop_requested`.
stop_pending: bool = false,
/// A restart is latched. No new step or turn starts until restart clears or execs.
pausing: bool = false,
/// The last turn continues once no restart or hold prevents it.
paused_for_restart: bool = false,
/// The last turn ended for lack of memory.
out_of_memory: bool = false,
/// Maximum automatic retries per request, for each turn.
max_retries: u8 = 3,

/// How many times in a row `before_turn_end` hooks may continue a turn.
pub const max_continues = 8;

/// The largest number of commands for one event.
pub const max_commands = Turn.max_commands + 4;

pub const Commands = std.ArrayList(Command);

pub const State = union(enum) {
    /// No turn runs.
    idle,
    /// Waits for the `turn_start` hooks.
    starting,
    running: Turn,
    /// Waits for the `before_turn_end` hooks.
    before_end,
    /// Waits for the `turn_end` hooks.
    ending,
};

pub const Hooks = enum { start, before_end, end };

pub const Event = union(enum) {
    /// The user queued this many prompts.
    prompted: u32,
    /// An event waits for its model.
    event_added,
    hooks_ran: union(Hooks) {
        start,
        /// The number of prompts that the hooks returned. The loop holds
        /// them until `take_input`.
        before_end: u32,
        end,
    },
    /// For the turn.
    turn: Turn.Event,
    /// The loop interrupted the agent (`.stop` to end, `.steer` to redirect).
    interrupt: Turn.Interrupt,
    /// The agent is stopping. It drops its waiting input. A turn ends at the
    /// next `interrupt` with `.stop`.
    stop_requested,
    /// Whether background jobs started by the agent still run.
    jobs_running: bool,
    /// Whether input waits without starting a turn.
    hold: bool,
    /// The loop removed this many queued prompts.
    unqueued: u32,
    /// The loop dropped the agent's queued prompts and events.
    input_dropped,
    /// A compaction outside a turn started.
    compaction_started,
    /// The compaction outside a turn ended.
    compaction_ended: CompactionEnd,
    /// The agent was restored at startup and may resume its last turn.
    restored,
    /// Latch a restart so the current turn pauses at the next safe step boundary.
    pause_for_restart,
    /// Startup completed. When true, start a turn on existing journal history
    /// without a new user prompt.
    resume_turn: bool,
    /// The restart was cancelled. When true, resume a turn that paused for it.
    unpause,
    /// `take_input` failed for lack of memory. The loop skipped the commands
    /// after it.
    out_of_memory,
    /// A command after the turn's end failed for lack of memory. The loop ran
    /// the commands after it.
    turn_ended_out_of_memory,
};

pub const Command = union(enum) {
    /// Runs the hooks on a worker. Answers with `hooks_ran`.
    run_hooks: Hooks,
    /// Adds the events that wait, then the prompts that wait, to the history.
    /// The prompts of `before_turn_end` hooks come before the queued prompts.
    take_input,
    /// For the turn.
    turn: Turn.Command,
    return_prompts,
    notice: Problem,
    /// The agent is stopping and idle. Stops its jobs and drops its input.
    stop_jobs,
    /// The agent became quiescent.
    quiesced,
};

/// How a compaction outside a turn ended.
pub const CompactionEnd = enum { done, interrupted, out_of_memory };

pub const Problem = enum {
    /// "before_turn_end hooks continued a turn 8 times in a row, so it ends"
    continue_limit,
    interrupted,
    out_of_memory,
};

/// Whether a turn or its hooks run.
pub fn busy(self: *const Agent) bool {
    return switch (self.state) {
        .idle => false,
        .starting, .running, .before_end, .ending => true,
    };
}

/// Whether the agent is quiescent, as the module comment defines it.
pub fn quiescent(self: *const Agent) bool {
    if (self.busy() or self.compacting or self.has_jobs or self.stop_pending) return false;
    if (self.paused_for_restart or self.resume_pending) return false;
    if (self.queued > 0) return false;
    return self.events == 0 or self.waiting_for_user or self.out_of_memory;
}

/// Processes `event` and appends resulting commands to `out` (capacity
/// `max_commands`). Appends `quiesced` when the agent becomes quiescent.
pub fn handle(self: *Agent, event: Event, out: *Commands) void {
    self.apply(event, out);
    const now = self.quiescent();
    if (now and self.stopping) self.stopping = false;
    if (now and !self.reported_quiescent) out.appendAssumeCapacity(.quiesced);
    self.reported_quiescent = now;
}

fn apply(self: *Agent, event: Event, out: *Commands) void {
    switch (event) {
        .prompted => |count| {
            assert(!self.stopping);
            self.queued += count;
            self.waiting_for_user = false;
            self.out_of_memory = false;
            if (self.mayStart() and !self.pausing and self.queued > 0) self.start(out);
        },
        .event_added => {
            self.events += 1;
            if (self.mayStart() and self.hasInput()) self.start(out);
        },
        .hooks_ran => |hooks| self.applyHooksRan(hooks, out),
        .turn => |turn_event| self.forward(turn_event, out),
        .interrupt => |kind| self.interrupt(kind, out),
        .stop_requested => self.requestStop(),
        .turn_ended_out_of_memory => self.out_of_memory = true,
        .jobs_running => |running| self.has_jobs = running,
        .hold => |held| {
            self.held = held;
            self.startWaiting(out);
        },
        .unqueued => |count| {
            assert(count <= self.queued);
            self.queued -= count;
        },
        .input_dropped => {
            self.queued = 0;
            self.events = 0;
        },
        .compaction_started => {
            assert(self.state == .idle);
            assert(!self.compacting);
            self.compacting = true;
        },
        .compaction_ended => |end| self.compactionEnded(end, out),
        .restored => self.resume_pending = true,
        .pause_for_restart => {
            self.pausing = true;
            if (self.state == .running) self.forward(.pause_at_step_end, out);
        },
        .resume_turn => |run| {
            self.resume_pending = false;
            if (run and self.state == .idle and !self.stopping and !self.interrupted and !self.out_of_memory) {
                self.waiting_for_user = false;
                self.out_of_memory = false;
                self.paused_for_restart = true;
                self.startWaiting(out);
            }
        },
        .unpause => {
            self.pausing = false;
            switch (self.state) {
                .running => |*turn| turn.pause_at_step_end = false,
                .idle, .starting, .before_end, .ending => {},
            }
            self.startWaiting(out);
        },
        .out_of_memory => switch (self.state) {
            .starting => {
                self.out_of_memory = true;
                out.appendAssumeCapacity(.{ .notice = .out_of_memory });
                self.turnEndHooks(out);
            },
            .running => self.forward(.out_of_memory, out),
            else => unreachable,
        },
    }
}

fn applyHooksRan(self: *Agent, hooks: @FieldType(Event, "hooks_ran"), out: *Commands) void {
    switch (hooks) {
        .start => {
            assert(self.state == .starting);
            if (self.interrupted or self.stopping) {
                out.appendAssumeCapacity(.{ .notice = .interrupted });
                return self.turnEndHooks(out);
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
    }
}

/// Starts a turn if the agent is free and has input or a paused turn.
fn startWaiting(self: *Agent, out: *Commands) void {
    if (!self.mayStart() or self.pausing) return;
    const was_paused = self.paused_for_restart;
    self.paused_for_restart = false;
    if (self.hasInput() or (was_paused and self.mayStartAgain())) self.start(out);
}

fn requestStop(self: *Agent) void {
    self.stopping = true;
    self.stop_pending = true;
    self.out_of_memory = false;
    self.queued = 0;
    self.events = 0;
    self.waiting_for_user = true;
}

/// Whether the agent holds waiting input until the user prompts it.
pub fn waitsForPrompt(self: *const Agent) bool {
    return self.waiting_for_user;
}

/// Whether the input that waits may start a turn.
fn mayStartAgain(self: *const Agent) bool {
    return !self.stopping and !self.pausing and !self.interrupted and !self.out_of_memory;
}

/// Whether a new turn may start now.
fn mayStart(self: *const Agent) bool {
    return !self.busy() and !self.compacting and !self.held;
}

fn hasInput(self: *const Agent) bool {
    if (!self.mayStartAgain()) return false;
    return self.queued > 0 or (self.events > 0 and !self.waiting_for_user);
}

/// Starts a turn with the input that waits, then runs the `turn_start` hooks.
fn start(self: *Agent, out: *Commands) void {
    self.continues = 0;
    self.state = .starting;
    out.appendAssumeCapacity(.take_input);
    self.tookPrompts();
    self.events = 0;
    out.appendAssumeCapacity(.{ .run_hooks = .start });
}

/// Starts a turn, optionally taking queued input first.
fn begin(self: *Agent, take: bool, out: *Commands) void {
    self.state = .{ .running = .{ .max_retries = self.max_retries } };
    if (take) {
        out.appendAssumeCapacity(.take_input);
        self.tookPrompts();
        self.events = 0;
    }
    self.forwardTurn(null, out);
}

fn tookPrompts(self: *Agent) void {
    if (self.queued == 0) return;
    self.queued = 0;
    self.continues = 0;
}

fn forward(self: *Agent, turn_event: Turn.Event, out: *Commands) void {
    assert(self.state == .running);
    if (turn_event == .interrupt and turn_event.interrupt == .stop) self.interrupted = true;
    self.forwardTurn(turn_event, out);
}

/// Sends `turn_event` to the turn, or begins the turn when it is null.
fn forwardTurn(self: *Agent, turn_event: ?Turn.Event, out: *Commands) void {
    const run = &self.state.running;
    var buffer: [Turn.max_commands]Turn.Command = undefined;
    var commands: Turn.Commands = .initBuffer(&buffer);
    if (turn_event) |given| run.handle(given, &commands) else run.begin(&commands);
    for (commands.items) |command| {
        switch (command) {
            .add_events => self.events = 0,
            .add_prompts => if (!self.interrupted) self.tookPrompts(),
            else => {},
        }
        out.appendAssumeCapacity(.{ .turn = command });
    }
    if (run.state != .done) return;
    self.turnEnded(commands.items[commands.items.len - 1].end, out);
}

/// Goes on after the turn ended with `outcome`.
fn turnEnded(self: *Agent, outcome: Turn.Outcome, out: *Commands) void {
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
    if (self.mayStartAgain()) {
        if (self.continues < max_continues) {
            self.state = .before_end;
            return out.appendAssumeCapacity(.{ .run_hooks = .before_end });
        }
        out.appendAssumeCapacity(.{ .notice = .continue_limit });
    }
    self.turnEndHooks(out);
}

/// Continues the turn with the `count` prompts of `before_turn_end` hooks, or
/// with the input that waits. Ends the turn when there is none.
fn continueWith(self: *Agent, count: u32, out: *Commands) void {
    assert(self.state == .before_end);
    if (count > 0 and self.mayStartAgain()) {
        self.continues += 1;
        return self.begin(true, out);
    }
    if (self.hasInput()) return self.begin(true, out);
    self.turnEndHooks(out);
}

fn turnEndHooks(self: *Agent, out: *Commands) void {
    self.state = .ending;
    out.appendAssumeCapacity(.{ .run_hooks = .end });
}

/// Starts a turn for the input that waits, or leaves the agent idle.
fn settle(self: *Agent, out: *Commands) void {
    if (self.interrupted or self.out_of_memory) {
        if (!self.pausing) {
            if (self.queued > 0) out.appendAssumeCapacity(.return_prompts);
            self.queued = 0;
        }
        self.waiting_for_user = true;
    }
    self.interrupted = false;
    self.state = .idle;
    if (self.stopping) return self.stopJobs(out);
    if (self.mayStart() and self.hasInput()) self.start(out);
}

fn stopJobs(self: *Agent, out: *Commands) void {
    assert(self.stopping);
    assert(self.stop_pending);
    self.stop_pending = false;
    self.paused_for_restart = false;
    self.resume_pending = false;
    self.queued = 0;
    self.events = 0;
    out.appendAssumeCapacity(.stop_jobs);
}

fn compactionEnded(self: *Agent, end: CompactionEnd, out: *Commands) void {
    assert(self.state == .idle);
    assert(self.compacting);
    self.compacting = false;
    if (self.stopping) return self.stopJobs(out);
    if (end != .done) {
        if (self.queued > 0) out.appendAssumeCapacity(.return_prompts);
        self.queued = 0;
        if (end == .out_of_memory) self.out_of_memory = true;
        self.paused_for_restart = false;
        self.waiting_for_user = true;
        return;
    }
    self.startWaiting(out);
}

fn interrupt(self: *Agent, kind: Turn.Interrupt, out: *Commands) void {
    switch (kind) {
        .stop => switch (self.state) {
            .idle => if (self.stop_pending and !self.compacting) self.stopJobs(out),
            .running => self.forward(.{ .interrupt = .stop }, out),
            .starting, .before_end, .ending => self.interrupted = true,
        },
        .steer => switch (self.state) {
            .running => self.forward(.{ .interrupt = .steer }, out),
            .idle, .starting, .before_end, .ending => {},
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
const begun_first = [_]Command{ .{ .turn = .add_events }, .{ .turn = .check_model } };
const begun = [_]Command{ .take_input, .{ .turn = .add_events }, .{ .turn = .check_model } };
const quiesced = [_]Command{.quiesced};
const unavailable: Event = .{ .turn = .{ .model = .unavailable } };
const turn_unavailable = [_]Command{ .{ .turn = .{ .notice = .model_unavailable } }, .{ .turn = .{ .end = .done } } };

/// The steps from a prompt to a streaming request.
const to_stream = [_]Step{
    .{ .{ .prompted = 1 }, &started },
    .{ .{ .hooks_ran = .start }, &begun_first },
    .{
        .{ .turn = .{ .model = .{ .ready = .{ .over_limit = false } } } },
        &.{ .{ .turn = .record_selection }, .{ .turn = .wait_tools } },
    },
    .{ .{ .turn = .tools_ready }, &.{ .{ .turn = .add_prompts }, .{ .turn = .prepare } } },
    .{ .{ .turn = .prepared }, &.{.{ .turn = .stream }} },
};

const finished: Event = .{ .turn = .{ .streamed = .{ .finished = .{
    .reason = .stop,
    .calls = 0,
    .events_pending = false,
} } } };
const kept = [_]Command{ .{ .turn = .record_usage }, .{ .turn = .keep_reply }, .{ .turn = .end_step } };

test "prompts during a turn wait and start the next turn without the turn_end hooks" {
    var agent: Agent = .{};
    try expectSteps(&agent, &to_stream ++ [_]Step{
        .{ .{ .prompted = 2 }, &.{} },
        .{ finished, &kept },
        .{ .{ .turn = .step_ended }, &([_]Command{.{ .turn = .{ .end = .done } }} ++ begun) },
    });
    try testing.expectEqual(0, agent.queued);
    try expectSteps(&agent, &.{
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &quiesced },
    });
    try testing.expect(!agent.busy());
}

test "before_turn_end prompts continue a turn at most max_continues times in a row" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
    });
    for (0..max_continues) |_| try expectSteps(&agent, &.{
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 1 } }, &begun },
    });
    try expectSteps(&agent, &.{
        .{ unavailable, &(turn_unavailable ++ [_]Command{ .{ .notice = .continue_limit }, .{ .run_hooks = .end } }) },
        .{ .{ .hooks_ran = .end }, &quiesced },
    });

    var prompted: Agent = .{ .continues = max_continues };
    try expectSteps(&prompted, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
    });
}

test "an interrupt ends the turn or its hooks and gives the queued prompts back" {
    var idle: Agent = .{};
    try expectSteps(&idle, &.{.{ .{ .interrupt = .stop }, &.{} }});
    try testing.expect(!idle.interrupted);

    var starting: Agent = .{};
    try expectSteps(&starting, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .start }, &.{ .{ .notice = .interrupted }, .{ .run_hooks = .end } } },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ quiesced) },
    });

    var running: Agent = .{};
    try expectSteps(&running, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .turn = .{ .model = .pending } }, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .turn = .record_interrupted },
                .{ .turn = .{ .notice = .interrupted } },
                .{ .turn = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ quiesced) },
    });

    var before_end: Agent = .{};
    try expectSteps(&before_end, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .{ .before_end = 2 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &quiesced },
    });

    var ending: Agent = .{};
    try expectSteps(&ending, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .stop }, &.{} },
        .{ .{ .hooks_ran = .end }, &([_]Command{.return_prompts} ++ quiesced) },
    });
}

test "a steer interrupt continues the same turn without ending hooks or a notice" {
    var running: Agent = .{};
    try expectSteps(&running, &to_stream ++ [_]Step{
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .interrupt = .steer }, &.{} },
        .{
            .{ .turn = .{ .streamed = .{ .failed = .{ .overflow = false } } } },
            &.{
                .{ .turn = .record_usage },
                .{ .turn = .drop_shown },
                .{ .turn = .keep_text },
                .{ .turn = .end_step },
            },
        },
        .{
            .{ .turn = .step_ended },
            &.{ .{ .turn = .reset_abort }, .{ .turn = .add_events }, .{ .turn = .check_model } },
        },
    });
    try testing.expect(!running.interrupted);
    try testing.expectEqual(@as(u32, 1), running.queued);
}

test "an event wakes an idle agent, but not one that waits for the user" {
    var awake: Agent = .{ .has_jobs = true };
    try expectSteps(&awake, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &.{} },
        .{ .event_added, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
    });
    try testing.expectEqual(0, awake.events);

    var waiting: Agent = .{ .has_jobs = true };
    try expectSteps(&waiting, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .turn = .record_interrupted },
                .{ .turn = .{ .notice = .interrupted } },
                .{ .turn = .{ .end = .done } },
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

test "out of memory ends the turn, and the agent becomes quiescent and says so" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .event_added, &.{} },
        .{
            .out_of_memory,
            &.{ .{ .turn = .{ .end = .out_of_memory } }, .{ .notice = .out_of_memory }, .{ .run_hooks = .end } },
        },
        .{
            .{ .hooks_ran = .end },
            &.{ .return_prompts, .quiesced },
        },
    });
}

test "stop ends the turn, stops the jobs, and the agent becomes quiescent without a reply" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .stop_requested, &.{} },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .turn = .record_interrupted },
                .{ .turn = .{ .notice = .interrupted } },
                .{ .turn = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &([_]Command{.stop_jobs} ++ quiesced) },
    });
    try testing.expect(!agent.stopping);
}

test "a prompt sent while paused for restart stays queued instead of starting" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .pause_for_restart, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
    });
    try testing.expectEqual(Agent.State.idle, agent.state);
    try testing.expectEqual(@as(u32, 1), agent.queued);
}

test "an agent with running jobs becomes quiescent once, when its jobs end" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .jobs_running = true }, &.{} },
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .{ .hooks_ran = .end }, &.{} },
    });
    try testing.expect(!agent.quiescent());
    try expectSteps(&agent, &.{
        .{ .{ .jobs_running = false }, &quiesced },
        .{ .{ .jobs_running = false }, &.{} },
    });
    try testing.expect(agent.quiescent());
}

test "a stopping agent stops its jobs, then becomes quiescent when they end" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .jobs_running = true }, &.{} },
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .stop_requested, &.{} },
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .turn = .record_interrupted },
                .{ .turn = .{ .notice = .interrupted } },
                .{ .turn = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &.{.stop_jobs} },
    });
    try testing.expect(agent.stopping);
    try testing.expect(!agent.quiescent());
    try expectSteps(&agent, &.{.{ .{ .jobs_running = false }, &quiesced }});
    try testing.expect(!agent.stopping);
}

test "compaction outside a turn holds the agent's input until it ends" {
    var done: Agent = .{};
    try expectSteps(&done, &.{
        .{ .compaction_started, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
    });
    try testing.expect(!done.quiescent());
    try expectSteps(&done, &.{.{ .{ .compaction_ended = .done }, &started }});

    var interrupted: Agent = .{};
    try expectSteps(&interrupted, &.{
        .{ .compaction_started, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .compaction_ended = .interrupted }, &([_]Command{.return_prompts} ++ quiesced) },
    });
    try testing.expect(interrupted.waiting_for_user);
    try testing.expect(!interrupted.out_of_memory);

    var oom: Agent = .{};
    try expectSteps(&oom, &.{
        .{ .compaction_started, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .{ .compaction_ended = .out_of_memory }, &([_]Command{.return_prompts} ++ quiesced) },
    });
    try testing.expect(oom.out_of_memory);
}

test "held input waits without starting a turn and keeps the agent from being quiescent" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .event_added, &.{} },
    });
    try testing.expect(!agent.quiescent());
    try expectSteps(&agent, &.{.{ .{ .hold = false }, &started }});
}

test "removing the held prompts makes the agent quiescent" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .{ .prompted = 2 }, &.{} },
        .{ .{ .unqueued = 2 }, &quiesced },
    });

    var dropped: Agent = .{};
    try expectSteps(&dropped, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .event_added, &.{} },
        .{ .input_dropped, &quiesced },
    });
}

test "a restored agent is not quiescent until startup decides whether it resumes" {
    var skipped: Agent = .{};
    try expectSteps(&skipped, &.{.{ .restored, &.{} }});
    try testing.expect(!skipped.quiescent());
    try expectSteps(&skipped, &.{.{ .{ .resume_turn = false }, &quiesced }});

    var resumed: Agent = .{};
    try expectSteps(&resumed, &.{
        .{ .restored, &.{} },
        .{ .{ .resume_turn = true }, &started },
    });
}

test "a held agent continues its last turn once the hold ends" {
    var restored: Agent = .{};
    try expectSteps(&restored, &.{
        .{ .restored, &.{} },
        .{ .{ .hold = true }, &.{} },
        .{ .{ .resume_turn = true }, &.{} },
        .{ .{ .hold = false }, &started },
    });
}

test "a held agent continues its paused turn once the hold ends" {
    var agent: Agent = .{ .reported_quiescent = false, .paused_for_restart = true, .pausing = true };
    try expectSteps(&agent, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .unpause, &.{} },
    });
    try testing.expect(!agent.quiescent());
    try expectSteps(&agent, &.{.{ .{ .hold = false }, &started }});
}

test "a paused turn stays paused when a hold ends before the restart is cancelled" {
    var agent: Agent = .{ .reported_quiescent = false, .paused_for_restart = true, .pausing = true };
    try expectSteps(&agent, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .{ .hold = false }, &.{} },
        .{ .unpause, &started },
    });
}

test "a held agent continues its last turn after a compaction" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .restored, &.{} },
        .{ .{ .hold = true }, &.{} },
        .{ .{ .resume_turn = true }, &.{} },
        .{ .compaction_started, &.{} },
        .{ .{ .hold = false }, &.{} },
        .{ .{ .compaction_ended = .done }, &started },
    });
}

test "a restored agent continues its last turn after a compaction or a cancelled restart" {
    var compacting: Agent = .{};
    try expectSteps(&compacting, &.{
        .{ .restored, &.{} },
        .{ .compaction_started, &.{} },
        .{ .{ .resume_turn = true }, &.{} },
        .{ .{ .compaction_ended = .done }, &started },
    });

    var pausing: Agent = .{};
    try expectSteps(&pausing, &.{
        .{ .restored, &.{} },
        .{ .pause_for_restart, &.{} },
        .{ .{ .resume_turn = true }, &.{} },
        .{ .unpause, &started },
    });
}

test "a running turn continues past its next step when the restart is cancelled" {
    var agent: Agent = .{};
    try expectSteps(&agent, to_stream[0..3] ++ [_]Step{
        .{ .pause_for_restart, &.{} },
        .{ .unpause, &.{} },
        .{ .{ .turn = .tools_ready }, &.{ .{ .turn = .add_prompts }, .{ .turn = .prepare } } },
    });
}

test "unpausing starts a turn for the prompts queued during a restart" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .pause_for_restart, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .unpause, &started },
    });
    try testing.expect(!agent.pausing);

    var waking_event: Agent = .{};
    try expectSteps(&waking_event, &.{
        .{ .pause_for_restart, &.{} },
        .{ .event_added, &.{} },
        .{ .unpause, &started },
    });
    try testing.expect(!waking_event.pausing);
}

test "a stop requested during a worker's step takes effect at the next interrupt" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .stop_requested, &.{} },
    });
    try testing.expect(agent.stopping);
    try testing.expectEqual(0, agent.queued);
    try expectSteps(&agent, &.{
        .{
            .{ .interrupt = .stop },
            &.{
                .{ .turn = .record_interrupted },
                .{ .turn = .{ .notice = .interrupted } },
                .{ .turn = .{ .end = .done } },
                .{ .run_hooks = .end },
            },
        },
        .{ .{ .hooks_ran = .end }, &([_]Command{.stop_jobs} ++ quiesced) },
    });
}

test "running out of memory after the turn ended leaves the agent waiting for the user" {
    var agent: Agent = .{};
    try expectSteps(&agent, &.{
        .{ .{ .prompted = 1 }, &started },
        .{ .{ .hooks_ran = .start }, &begun_first },
        .{ unavailable, &(turn_unavailable ++ [_]Command{.{ .run_hooks = .before_end }}) },
        .{ .turn_ended_out_of_memory, &.{} },
        .{ .{ .hooks_ran = .{ .before_end = 0 } }, &.{.{ .run_hooks = .end }} },
        .{ .event_added, &.{} },
        .{ .{ .hooks_ran = .end }, &quiesced },
    });
    try testing.expect(agent.waiting_for_user);
}

test "stopping an idle agent with held or pausing input waits for interrupt to emit stop_jobs and quiesced" {
    var held_prompt: Agent = .{};
    try expectSteps(&held_prompt, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .stop_requested, &.{} },
    });
    try testing.expect(held_prompt.stopping);
    try testing.expect(!held_prompt.quiescent());
    try expectSteps(&held_prompt, &.{.{ .{ .interrupt = .stop }, &.{ .stop_jobs, .quiesced } }});
    try testing.expect(!held_prompt.stopping);
    try testing.expect(held_prompt.quiescent());

    var held_event: Agent = .{};
    try expectSteps(&held_event, &.{
        .{ .{ .hold = true }, &.{} },
        .{ .event_added, &.{} },
        .{ .stop_requested, &.{} },
    });
    try testing.expect(held_event.stopping);
    try testing.expect(!held_event.quiescent());
    try expectSteps(&held_event, &.{.{ .{ .interrupt = .stop }, &.{ .stop_jobs, .quiesced } }});
    try testing.expect(!held_event.stopping);
    try testing.expect(held_event.quiescent());

    var paused_prompt: Agent = .{};
    try expectSteps(&paused_prompt, &.{
        .{ .pause_for_restart, &.{} },
        .{ .{ .prompted = 1 }, &.{} },
        .{ .stop_requested, &.{} },
    });
    try testing.expect(paused_prompt.stopping);
    try testing.expect(!paused_prompt.quiescent());
    try expectSteps(&paused_prompt, &.{.{ .{ .interrupt = .stop }, &.{ .stop_jobs, .quiesced } }});
    try testing.expect(!paused_prompt.stopping);
    try testing.expect(paused_prompt.quiescent());
}

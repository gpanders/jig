//! Runs the agent tree of one core in WebAssembly, so a page can run the
//! real `Tree` and `Agent` state machines: spawns and their limits,
//! messages, interrupts and stops.
//!
//! The module stands in for the loop. It drives each turn the way the loop
//! does when every model reply ends without tool calls. A spawn, or a
//! message to a descendant, opens a job of the sender that waits for the
//! recipient. The job ends when the recipient becomes quiescent. Its result
//! is an event for the sender. Each export writes the agents and the
//! result of the call as JSON to the output buffer and returns its length.

const std = @import("std");

const Agent = @import("../core/Agent.zig");
const agent_tree = @import("../core/tree.zig");

const Tree = agent_tree.Tree(u32);
const gpa = std.heap.wasm_allocator;

/// The most events that one turn takes from its start to its end.
const max_steps = 64;
/// The most agents that the module keeps.
const max_agents = 32;
/// The most jobs that the module keeps.
const max_jobs = 64;

/// A job of agent `owner` that waits for agent `target`.
const Job = struct { owner: u32, target: u32 };

var tree: Tree = .init(0, 0);
var limits: agent_tree.Limits = .{};
var next: u32 = 1;
var jobs: [max_jobs]Job = undefined;
var job_count: usize = 0;
var output: [16 * 1024]u8 = undefined;

const Result = union(enum) {
    none,
    spawned: agent_tree.Spawned,
    refused: agent_tree.Refusal,
    stopped: []const u32,
};

/// Returns the address of the output buffer.
export fn outputPtr() [*]const u8 {
    return &output;
}

/// Replaces the tree with one idle root. The tree refuses spawns deeper than
/// `depth` and more than `agents` busy children.
export fn reset(depth: u32, agents: u32) usize {
    tree.deinit(gpa);
    tree = .init(0, 0);
    limits = .{ .depth = depth, .agents = agents };
    next = 1;
    job_count = 0;
    return show(.none);
}

/// The user sends a prompt to agent `number`.
export fn prompt(number: u32) usize {
    return deliver(null, number, .{ .wakes = true });
}

/// Agent `from` sends a message to agent `to`. With `now`, the message ends
/// the recipient's current step.
export fn message(from: u32, to: u32, now: bool) usize {
    return deliver(from, to, .{ .wakes = true, .interrupt = now });
}

/// Agent `parent` spawns a child, which starts a turn for its task.
export fn spawn(parent: u32) usize {
    if (tree.count() + 1 >= max_agents) @trap();
    tree.reserve(gpa) catch @trap();
    const number = next;
    const spawned = tree.spawn(number, parent, number, limits, 0);
    if (spawned == .started) {
        next += 1;
        start(number);
        open(parent, number);
    }
    return show(.{ .spawned = spawned });
}

/// The model replies to agent `number` without tool calls, so its turn ends.
export fn finish(number: u32) usize {
    advance(number, .idle);
    return show(.none);
}

/// The user interrupts agent `number`. Only its turn ends.
export fn interrupt(number: u32) usize {
    handle(number, .{ .interrupt = .stop });
    advance(number, .idle);
    return show(.none);
}

/// The user stops agent `number`.
export fn stop(number: u32) usize {
    var stopped: [max_agents]u32 = undefined;
    var count: usize = 0;
    var each = tree.stop(number);
    while (each.next()) |held| : (count += 1) stopped[count] = held;
    for (stopped[0..count]) |held| {
        handle(held, .{ .interrupt = .stop });
        advance(held, .idle);
    }
    return show(.{ .stopped = stopped[0..count] });
}

fn deliver(from: ?u32, to: u32, send: agent_tree.Send) usize {
    if (tree.refusal(from, to, send, limits)) |refused| return show(.{ .refused = refused });
    if (send.interrupt and tree.agent(to).busy()) handle(to, .{ .interrupt = .steer });
    start(to);
    if (from) |sender| if (tree.isBelow(to, sender)) open(sender, to);
    return show(.none);
}

fn open(owner: u32, target: u32) void {
    for (jobs[0..job_count]) |job| {
        if (job.owner == owner and job.target == target) return;
    }
    if (job_count == max_jobs) @trap();
    jobs[job_count] = .{ .owner = owner, .target = target };
    job_count += 1;
    if (!tree.agent(owner).has_jobs) handle(owner, .{ .jobs_running = true });
}

/// Stops the jobs of `owner`. Their ends start no turn.
fn close(owner: u32) void {
    var kept: usize = 0;
    var closed = false;
    for (jobs[0..job_count]) |job| {
        if (job.owner == owner) {
            closed = true;
        } else {
            jobs[kept] = job;
            kept += 1;
        }
    }
    job_count = kept;
    if (closed) handle(owner, .{ .jobs_running = false });
}

/// Ends the jobs that wait for `target`, which became quiescent. Each owner
/// receives the result as an event.
fn finished(target: u32) void {
    var owners: [max_jobs]u32 = undefined;
    var ended: usize = 0;
    var kept: usize = 0;
    for (jobs[0..job_count]) |job| {
        if (job.target == target) {
            owners[ended] = job.owner;
            ended += 1;
        } else {
            jobs[kept] = job;
            kept += 1;
        }
    }
    job_count = kept;
    for (owners[0..ended]) |owner| {
        if (!tree.agent(owner).stopping) handle(owner, .event_added);
        if (jobsOf(owner) == 0) handle(owner, .{ .jobs_running = false });
        advance(owner, .streaming);
    }
}

fn jobsOf(owner: u32) usize {
    var count: usize = 0;
    for (jobs[0..job_count]) |job| {
        if (job.owner == owner) count += 1;
    }
    return count;
}

/// Queues one prompt for agent `number` and advances it until the model
/// replies, or until it waits for its current turn to end.
fn start(number: u32) void {
    handle(number, .{ .prompted = 1 });
    advance(number, .streaming);
}

const Goal = enum { streaming, idle };

/// Answers the commands of agent `number` until it reaches `goal`.
fn advance(number: u32, goal: Goal) void {
    for (0..max_steps) |_| {
        const event = nextEvent(tree.agent(number), goal) orelse return;
        handle(number, event);
    }
    @trap();
}

fn nextEvent(machine: *const Agent, goal: Goal) ?Agent.Event {
    return switch (machine.state) {
        .idle => null,
        .starting => .{ .hooks_ran = .start },
        .before_end => .{ .hooks_ran = .{ .before_end = 0 } },
        .ending => .{ .hooks_ran = .end },
        .running => |turn| switch (turn.state) {
            .waiting_model => .{ .turn = .{ .model = .{ .ready = .{ .over_limit = false } } } },
            .compacting => .{ .turn = .{ .compacted = .ok } },
            .waiting_tools => .{ .turn = .tools_ready },
            .preparing => .{ .turn = .prepared },
            .streaming => if (goal == .streaming) null else .{ .turn = .{ .streamed = .{ .finished = .{
                .reason = .stop,
                .calls = 0,
                .events_pending = false,
            } } } },
            .retrying => .{ .turn = .retried },
            .ending_step => .{ .turn = .step_ended },
            .calling, .done => @trap(),
        },
    };
}

fn handle(number: u32, event: Agent.Event) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var commands: Agent.Commands = .initBuffer(&buffer);
    tree.handle(number, event, &commands);
    for (commands.items) |command| switch (command) {
        .stop_jobs => close(number),
        .quiesced => finished(number),
        else => {},
    };
}

fn show(result: Result) usize {
    var writer: std.Io.Writer = .fixed(&output);
    write(&writer, result) catch @trap();
    return writer.end;
}

fn write(writer: *std.Io.Writer, result: Result) std.Io.Writer.Error!void {
    try writer.writeAll("{\"agents\":[");
    var all = tree.iterate();
    var first = true;
    while (all.next()) |number| {
        if (!first) try writer.writeByte(',');
        first = false;
        const machine = tree.agent(number);
        try writer.print(
            "{{\"number\":{d},\"parent\":{?d},\"depth\":{d},\"state\":\"{t}\"," ++
                "\"stopping\":{},\"quiescent\":{},\"jobs\":{d}}}",
            .{
                number,
                tree.parent(number),
                tree.depth(number),
                machine.state,
                machine.stopping,
                machine.quiescent(),
                jobsOf(number),
            },
        );
    }
    try writer.writeAll("],\"result\":");
    switch (result) {
        .none => try writer.writeAll("null"),
        .spawned => |spawned| try writer.print("{{\"spawned\":\"{t}\"}}", .{spawned}),
        .refused => |refused| try writer.print("{{\"refused\":\"{t}\"}}", .{refused}),
        .stopped => |numbers| {
            try writer.writeAll("{\"stopped\":[");
            for (numbers, 0..) |number, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.print("{d}", .{number});
            }
            try writer.writeAll("]}");
        },
    }
    try writer.writeByte('}');
}

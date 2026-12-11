//! Runs the agent tree of one core in WebAssembly, so a page can run the
//! real `Tree` and `Agent` state machines: spawns and their limits,
//! messages, interrupts and stops.
//!
//! The module stands in for the loop. It drives each run the way the loop
//! does when every model reply ends without tool calls. Each export writes
//! the agents and the result of the call as JSON to the output buffer and
//! returns its length.

const std = @import("std");

const Agent = @import("../core/Agent.zig");
const agent_tree = @import("../core/Tree.zig");

const Tree = agent_tree.Tree(u32);
const gpa = std.heap.wasm_allocator;

/// The most events that one run takes from its start to its end.
const max_steps = 64;
/// The most agents that the module keeps.
const max_agents = 32;

var tree: Tree = .init(0, 0);
var limits: agent_tree.Limits = .{};
var next: u32 = 1;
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
    return show(.none);
}

/// The user sends a prompt to agent `number`.
export fn prompt(number: u32) usize {
    return deliver(null, number, .{ .wakes = true });
}

/// Agent `from` sends a message to agent `to`. With `now`, the message ends
/// the recipient's current turn.
export fn message(from: u32, to: u32, now: bool) usize {
    return deliver(from, to, .{ .wakes = true, .interrupt = now });
}

/// Agent `parent` spawns a child, which starts a run for its task.
export fn spawn(parent: u32) usize {
    if (tree.count() + 1 >= max_agents) @trap();
    tree.reserve(gpa) catch @trap();
    const number = next;
    const spawned = tree.spawn(number, parent, number, limits, 0);
    if (spawned == .started) {
        next += 1;
        start(number);
    }
    return show(.{ .spawned = spawned });
}

/// The model replies to agent `number` without tool calls, so its run ends.
export fn finish(number: u32) usize {
    advance(number, .idle);
    return show(.none);
}

/// The user interrupts agent `number`. Only its run ends.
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
    return show(.none);
}

/// Queues one prompt for agent `number` and advances it until the model
/// replies, or until it waits for its current run to end.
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
        .running => |run| switch (run.state) {
            .waiting_model => .{ .run = .{ .model = .{ .ready = .{ .over_limit = false } } } },
            .compacting => .{ .run = .{ .compacted = .ok } },
            .waiting_tools => .{ .run = .tools_ready },
            .preparing => .{ .run = .prepared },
            .streaming => if (goal == .streaming) null else .{ .run = .{ .streamed = .{ .finished = .{
                .reason = .stop,
                .calls = 0,
                .events_pending = false,
            } } } },
            .retrying => .{ .run = .retried },
            .ending_turn => .{ .run = .turn_ended },
            .calling, .done => @trap(),
        },
    };
}

fn handle(number: u32, event: Agent.Event) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var commands: Agent.Commands = .initBuffer(&buffer);
    tree.handle(number, event, &commands);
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
            "{{\"number\":{d},\"parent\":{?d},\"depth\":{d},\"state\":\"{t}\",\"stopping\":{},\"quiescent\":{}}}",
            .{ number, tree.parent(number), tree.depth(number), machine.state, machine.stopping, machine.quiescent() },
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

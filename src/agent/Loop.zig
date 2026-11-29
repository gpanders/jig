//! The state of the loop task. No other task can reach it.

const std = @import("std");

const provider = @import("../provider.zig");
const trace = @import("../trace.zig");
const models = @import("../models.zig");
const protocol = @import("../protocol.zig");
const content = @import("../ui/content.zig");
const actions = @import("../ui/actions.zig");
const dialogs = @import("../ui/dialog.zig");
const journal = @import("../journal.zig");
const tools = @import("../tools.zig");
const compaction = @import("../compaction.zig");
const Latch = @import("../Latch.zig");
const wire = @import("../wire.zig");
const Notice = protocol.Notice;
const Request = protocol.Request;
const ClientSink = protocol.Sink(protocol.Message, .blocking);
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Core = @import("core.zig").Core;
const Outbox = @import("Outbox.zig");
const connection = @import("connection.zig");
const Peer = connection.Peer;
const Session = @import("Session.zig");
const Run = @import("Run.zig");

const Loop = @This();

core: *Core,
clients: Clients = .{},
problems: Problems,
/// The connection that gets the response to a restart. The restart runs
/// once that response went to its UI.
restarting: ?u32 = null,
/// Prompts queued for the next request.
queued: std.ArrayList([]const u8),
/// Active prompt run or compaction.
running: bool = false,
/// When the run that the UI shows started, in Unix milliseconds. Null
/// while idle.
run_started_ms: ?i64 = null,
/// The prompts of a run of the root whose `run_start` hooks run.
starting: ?Core.Prompts = null,
/// Every agent of the tree, the root first.
agents: Agents = undefined,
/// The root session's reply so far, as sent to the UI, for a replay.
streaming: Streaming = .{},
/// Pending model's full name as selected when the run started. Replacing it
/// before its catalog loads counts as the model disappearing.
waited: ?[]const u8 = null,
/// A worker writes a summary.
compacting: bool = false,
stopping: bool = false,
/// The core stops. The loop ends once its work ended.
ending: bool = false,
/// The worker tasks that the loop started (runs, jobs and UI attach).
workers: Workers = .{},
/// The functions of actions that run.
functions: u32 = 0,
/// The replies that handlers of dialogs, other than those of the core, have
/// not handled yet.
deliveries: u32 = 0,
calls: Calls = .{},
/// Cached extension actions, refreshed at startup and on `.rebound`.
custom_actions: []actions.Available = &.{},
open_dialogs: Dialogs = .{},
/// The user interrupted the last run, so events wait for their next prompt.
waiting_for_user: bool = false,
/// Events for the model. They go into the history before the next request.
pending_events: std.ArrayList(provider.Event) = .empty,
/// The activity that the last status reported.
reported: ?Reported = null,
/// The text of the activity of the run, as a tool set it. Null for "Working".
activity_text: ?[]const u8 = null,
catalog: Core.CatalogState = .idle,

/// How many times in a row `before_run_end` hooks can continue a run.
pub const max_continues = 8;

pub const Reply = struct { id: protocol.RequestId, to: Peer };

/// The connections and the UIs and subscribers among them.
const Clients = struct {
    /// The attached UIs, in the order they attached. The first one is the
    /// primary UI.
    uis: std.ArrayList(Peer) = .empty,
    /// The agent whose transcript `subscribers` get.
    subscribed: ?[]const u8 = null,
    subscribers: std.ArrayList(Peer) = .empty,
    /// The only connection that gets messages while one client resyncs,
    /// attaches or gets a replay.
    only: ?Peer = null,
    /// The connections that sent a request and did not close.
    connections: std.ArrayList(u32) = .empty,
    /// Whether the messages sent now count toward the outbox's limit.
    budget: Outbox.Budget = .limited,
    /// The UIs whose ui_attach hooks run.
    pending: std.ArrayList(PendingAttach) = .empty,
    /// Tells an attach from the attaches before it.
    attach_seq: u32 = 0,
    /// The notices that came while no UI was attached, for the next one.
    unseen: std.ArrayList(Notice) = .empty,
    /// Prompts that an interrupt returned while no UI was attached, for the next one.
    returned: ?[]const u8 = null,

    const max_unseen = 16;

    /// An attach that waits on `ui_attach` hooks. Its UI gets nothing else
    /// from the session until the response.
    const PendingAttach = struct {
        id: protocol.RequestId,
        peer: Peer,
        seq: u32,
    };

    fn deinit(self: *Clients, gpa: Allocator) void {
        for (self.unseen.items) |notice| gpa.free(notice.text);
        self.unseen.deinit(gpa);
        if (self.returned) |text| gpa.free(text);
        self.subscribers.clearRetainingCapacity();
        self.endSubscriptions(gpa);
        self.subscribers.deinit(gpa);
        self.uis.deinit(gpa);
        self.pending.deinit(gpa);
        self.connections.deinit(gpa);
        self.* = undefined;
    }

    /// Adds the connection `serial` once it sent a request.
    fn add(self: *Clients, gpa: Allocator, serial: u32) Allocator.Error!void {
        if (std.mem.findScalar(u32, self.connections.items, serial) != null) return;
        try self.connections.append(gpa, serial);
    }

    /// Drops every reference to the connection `serial`.
    fn forget(self: *Clients, gpa: Allocator, serial: u32) void {
        if (std.mem.findScalar(u32, self.connections.items, serial)) |index| _ = self.connections.swapRemove(index);
        self.removeUi(serial);
        if (self.pendingIndex(serial)) |index| _ = self.pending.orderedRemove(index);
        self.unsubscribe(gpa, serial);
    }

    /// Fails each attach that waits and detaches each UI.
    fn close(self: *Clients) void {
        while (self.pending.items.len > 0) self.dropAttach(0);
        self.uis.clearRetainingCapacity();
    }

    const Focus = struct { only: ?Peer, budget: Outbox.Budget };

    /// Sends the messages that follow only to `peer`, outside the outbox's
    /// limit, until `unfocus`. Returns what `unfocus` takes.
    fn focus(self: *Clients, peer: Peer) Focus {
        const before: Focus = .{ .only = self.only, .budget = self.budget };
        self.only = peer;
        self.budget = .exempt;
        return before;
    }

    fn unfocus(self: *Clients, before: Focus) void {
        self.only = before.only;
        self.budget = before.budget;
    }

    /// Adds `peer` to the subscribers of the agent `id`. Takes ownership of `id`.
    fn subscribe(self: *Clients, gpa: Allocator, peer: Peer, id: []const u8) Allocator.Error!void {
        errdefer gpa.free(id);
        try self.subscribers.append(gpa, peer);
        if (self.subscribed == null) self.subscribed = id else gpa.free(id);
    }

    /// Tells each subscriber that its subscription ended, then drops them all.
    fn endAllSubscriptions(self: *Clients, gpa: Allocator) void {
        if (self.subscribed) |id| for (self.subscribers.items) |peer| {
            peer.send(.{ .subscription_end = gpa.dupe(u8, id) catch continue }, .limited);
        };
        self.subscribers.clearRetainingCapacity();
        self.endSubscriptions(gpa);
    }

    /// Adds an attach that waits on its hooks. Returns its sequence number.
    fn queueAttach(self: *Clients, gpa: Allocator, id: protocol.RequestId, peer: Peer) Allocator.Error!u32 {
        const seq = self.attach_seq +% 1;
        try self.pending.append(gpa, .{ .id = id, .peer = peer, .seq = seq });
        self.attach_seq = seq;
        return seq;
    }

    /// Removes the attach `seq` and returns it. Null when it is gone.
    fn takeAttach(self: *Clients, seq: u32) ?PendingAttach {
        for (self.pending.items, 0..) |pending, index| {
            if (pending.seq == seq) return self.pending.orderedRemove(index);
        }
        return null;
    }

    /// Fails the attach at `index`.
    fn dropAttach(self: *Clients, index: usize) void {
        const pending = self.pending.orderedRemove(index);
        pending.peer.send(
            .{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .detached } } } },
            .exempt,
        );
    }

    /// Frees the notices and the returned prompts kept for the next UI.
    fn dropKept(self: *Clients, gpa: Allocator) void {
        for (self.unseen.items) |notice| gpa.free(notice.text);
        self.unseen.clearRetainingCapacity();
        if (self.returned) |text| gpa.free(text);
        self.returned = null;
    }

    /// Whether `ui` is attached or attaches now.
    fn isAttached(self: *const Clients, ui: Peer) bool {
        return self.uiIndex(ui.serial) != null or self.isPending(ui);
    }

    /// Whether `ui` is a UI whose attach is in progress.
    fn isPending(self: *const Clients, ui: Peer) bool {
        return self.pendingIndex(ui.serial) != null;
    }

    /// Whether `ui` is the primary UI of the session: the UI that attached
    /// first of those still attached.
    fn isPrimary(self: *const Clients, ui: Peer) bool {
        return self.uis.items.len > 0 and self.uis.items[0].eql(ui);
    }

    fn isSubscriber(self: *const Clients, ui: Peer) bool {
        return self.subscriberIndex(ui.serial) != null;
    }

    fn uiIndex(self: *const Clients, serial: u32) ?usize {
        for (self.uis.items, 0..) |peer, index| if (peer.serial == serial) return index;
        return null;
    }

    fn pendingIndex(self: *const Clients, serial: u32) ?usize {
        for (self.pending.items, 0..) |pending, index| if (pending.peer.serial == serial) return index;
        return null;
    }

    fn subscriberIndex(self: *const Clients, serial: u32) ?usize {
        for (self.subscribers.items, 0..) |peer, index| if (peer.serial == serial) return index;
        return null;
    }

    fn removeUi(self: *Clients, serial: u32) void {
        if (self.uiIndex(serial)) |index| _ = self.uis.orderedRemove(index);
    }

    fn unsubscribe(self: *Clients, gpa: Allocator, serial: u32) void {
        const index = self.subscriberIndex(serial) orelse return;
        _ = self.subscribers.swapRemove(index);
        if (self.subscribers.items.len == 0) self.endSubscriptions(gpa);
    }

    fn endSubscriptions(self: *Clients, gpa: Allocator) void {
        assert(self.subscribers.items.len == 0);
        if (self.subscribed) |id| gpa.free(id);
        self.subscribed = null;
    }

    /// Sends a response to the client that asked, unless its connection closed.
    fn respond(self: *Clients, gpa: Allocator, reply: Reply, outcome: protocol.Response.Outcome) void {
        const message: protocol.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
        if (std.mem.findScalar(u32, self.connections.items, reply.to.serial) == null) {
            return message.deinit(gpa);
        }
        reply.to.send(message, self.budget);
    }

    /// Sends transcript messages to the subscribers and other messages to the
    /// attached UIs. Without a UI, keeps recent notices and returned prompts
    /// for the next UI and drops other messages.
    fn send(self: *Clients, gpa: Allocator, message: protocol.Message) void {
        if (self.only) |peer| return peer.send(message, self.budget);
        if (forAgent(message)) return self.sendAll(gpa, self.subscribers.items, message);
        if (self.uis.items.len > 0) return self.sendAll(gpa, self.uis.items, message);
        switch (message) {
            .notice => |notice| self.keepUnseen(gpa, notice),
            .prompts_returned => |returned| self.keepReturned(gpa, returned.text),
            else => message.deinit(gpa),
        }
    }

    fn sendAll(self: *Clients, gpa: Allocator, peers: []const Peer, message: protocol.Message) void {
        if (peers.len == 0) return message.deinit(gpa);
        for (peers[1..]) |peer| {
            peer.send(wire.own(protocol.Message, gpa, message) catch continue, self.budget);
        }
        peers[0].send(message, self.budget);
    }

    /// Whether `message` belongs to an agent's transcript, which only its
    /// subscribers get.
    fn forAgent(message: protocol.Message) bool {
        return switch (message) {
            .replay_start,
            .replay_end,
            .user_message,
            .text_delta,
            .thinking_delta,
            .stream_discard,
            .tool_call,
            .tool_start,
            .tool_output,
            .tool_result,
            .event,
            => true,
            else => false,
        };
    }

    /// Keeps returned prompts, which it owns, for the next UI.
    fn keepReturned(self: *Clients, gpa: Allocator, text: []const u8) void {
        const old = self.returned orelse {
            self.returned = text;
            return;
        };
        defer gpa.free(text);
        self.returned = std.mem.join(gpa, "\n\n", &.{ old, text }) catch return;
        gpa.free(old);
    }

    /// Keeps a notice, which it owns, for the next UI, or frees it.
    fn keepUnseen(self: *Clients, gpa: Allocator, notice: Notice) void {
        if (self.unseen.items.len < max_unseen) {
            if (self.unseen.append(gpa, notice)) return else |_| {}
        }
        gpa.free(notice.text);
    }
};

/// The problems that hold now, which each UI gets when it attaches.
const Problems = struct {
    items: []const Core.Problem,
    /// Holds the items after the first replace.
    arena: ?std.heap.ArenaAllocator = null,

    fn deinit(self: *Problems) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = undefined;
    }

    /// Replaces the problems of the sources in `read` with `found`.
    fn replace(
        self: *Problems,
        gpa: Allocator,
        read: std.EnumSet(Core.Problem.Source),
        found: []const Core.Problem,
    ) error{OutOfMemory}!void {
        var next: std.heap.ArenaAllocator = .init(gpa);
        errdefer next.deinit();
        const arena = next.allocator();
        var items: std.ArrayList(Core.Problem) = .empty;
        for (self.items) |problem| {
            if (!read.contains(problem.source)) try items.append(arena, try copies(arena, problem));
        }
        for (found) |problem| {
            assert(read.contains(problem.source));
            try items.append(arena, try copies(arena, problem));
        }
        if (self.arena) |*old| old.deinit();
        self.arena = next;
        self.items = items.items;
    }

    fn copies(arena: Allocator, problem: Core.Problem) error{OutOfMemory}!Core.Problem {
        return .{ .source = problem.source, .kind = problem.kind, .text = try arena.dupe(u8, problem.text) };
    }
};

/// The calls that run now, oldest first. The newest one gets the actions.
const Calls = struct {
    running: std.ArrayList(Running) = .empty,
    /// The ids of subagents' calls that have not started.
    nested: std.ArrayList([]const u8) = .empty,

    const Running = struct {
        id: []const u8,
        started_ms: i64,
        /// Named `tool.action`.
        actions: []const actions.Available,
        /// A subagent's call, which a replay leaves out.
        nested: bool,
        /// The end of the call's output, for a replay.
        output: std.ArrayList(u8) = .empty,

        fn deinit(self: *Running, gpa: Allocator) void {
            gpa.free(self.id);
            actions.freeList(gpa, self.actions);
            self.output.deinit(gpa);
            self.* = undefined;
        }

        fn show(self: *Running, gpa: Allocator, text: []const u8) error{OutOfMemory}!void {
            try self.output.appendSlice(gpa, text);
            const kept = self.output.items;
            // Cuts at twice the bound, so that each chunk does not move the rest.
            if (kept.len <= 2 * tools.max_output_bytes) return;
            self.output.replaceRangeAssumeCapacity(0, protocol.outputTail(kept, tools.max_output_bytes), &.{});
        }

        /// The end of the output, at most `tools.max_output_bytes`.
        fn tail(self: *const Running) []const u8 {
            const kept = self.output.items;
            return kept[protocol.outputTail(kept, tools.max_output_bytes)..];
        }
    };

    fn deinit(self: *Calls, gpa: Allocator) void {
        self.clear(gpa);
        self.running.deinit(gpa);
        self.nested.deinit(gpa);
        self.* = undefined;
    }

    fn clear(self: *Calls, gpa: Allocator) void {
        for (self.running.items) |*call| call.deinit(gpa);
        self.running.clearRetainingCapacity();
        for (self.nested.items) |id| gpa.free(id);
        self.nested.clearRetainingCapacity();
    }

    /// Drops the root session's calls. Subagents' calls go on after its run ends.
    fn endRun(self: *Calls, gpa: Allocator) void {
        var at: usize = 0;
        while (at < self.running.items.len) {
            if (self.running.items[at].nested) {
                at += 1;
                continue;
            }
            var call = self.running.orderedRemove(at);
            call.deinit(gpa);
        }
    }

    /// The root session's newest call.
    fn newest(self: *const Calls) ?Running {
        var at = self.running.items.len;
        while (at > 0) {
            at -= 1;
            if (!self.running.items[at].nested) return self.running.items[at];
        }
        return null;
    }

    /// Notes a subagent's call `id` before it starts.
    fn nest(self: *Calls, gpa: Allocator, id: []const u8) void {
        const copy = gpa.dupe(u8, id) catch return;
        self.nested.append(gpa, copy) catch gpa.free(copy);
    }

    fn start(self: *Calls, gpa: Allocator, started: @FieldType(protocol.Message, "tool_start")) Allocator.Error!void {
        const id = try gpa.dupe(u8, started.call_id);
        errdefer gpa.free(id);
        const list = try actions.copyList(gpa, started.actions);
        errdefer actions.freeList(gpa, list);
        const nested = for (self.nested.items, 0..) |pending, at| {
            if (!std.mem.eql(u8, pending, id)) continue;
            gpa.free(self.nested.swapRemove(at));
            break true;
        } else false;
        try self.running.append(
            gpa,
            .{ .id = id, .started_ms = started.started_ms, .actions = list, .nested = nested },
        );
    }

    fn show(self: *Calls, gpa: Allocator, id: []const u8, text: []const u8) void {
        const at = self.index(id) orelse return;
        const call = &self.running.items[at];
        if (call.nested) return;
        // ziglint-ignore: Z026
        call.show(gpa, text) catch {};
    }

    /// Drops the call `id`. False when it does not run.
    fn end(self: *Calls, gpa: Allocator, id: []const u8) bool {
        const at = self.index(id) orelse return false;
        var call = self.running.orderedRemove(at);
        call.deinit(gpa);
        return true;
    }

    fn index(self: *const Calls, id: []const u8) ?usize {
        for (self.running.items, 0..) |call, at| {
            if (std.mem.eql(u8, call.id, id)) return at;
        }
        return null;
    }
};

/// A copy of an activity, with its text cut to a bounded size.
const Reported = struct {
    buffer: [max_bytes]u8 = undefined,
    len: u16 = 0,
    progress: ?u8 = null,

    const max_bytes = 256;

    fn from(activity: protocol.Activity) Reported {
        var reported: Reported = .{ .progress = activity.progress };
        const cut = content.cut(activity.text, max_bytes);
        @memcpy(reported.buffer[0..cut], activity.text[0..cut]);
        reported.len = @intCast(cut);
        return reported;
    }

    fn text(self: *const Reported) []const u8 {
        return self.buffer[0..self.len];
    }

    fn same(a: ?Reported, b: ?Reported) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return left.progress == right.progress and std.mem.eql(u8, left.text(), right.text());
    }
};

/// One agent of the tree: its session and the state of its run.
pub const Agent = struct {
    /// Null while a worker holds the session.
    session: ?*Session,
    run: ?Run = null,
    /// Its id, as `Session.id` holds it. Empty for the root.
    id: []const u8 = "",
    /// The wire id of the call that started it. Empty for the root.
    call: []const u8 = "",
    /// The name of its definition. Empty for the root.
    name: []const u8 = "",
    /// Its task, for the user. Empty for the root.
    title: []const u8 = "",
    /// Ends the run of a subagent. Null for the root, whose run `esc` ends.
    abort: ?*Latch = null,
    /// The `agent_end` message for UIs when it ends, made when it starts
    /// so that it cannot fail.
    end: ?protocol.Message = null,
    /// The agent that started it. Null for the root.
    parent: ?*Agent = null,
    /// How many of the subagents that it started have not ended.
    children: u32 = 0,
    /// Events for the model of an agent with a parent. The root's wait in
    /// `Loop.pending_events`.
    events: std.ArrayList(provider.Event) = .empty,
    out_of_memory: bool = false,
    /// Whether a worker runs its run hooks.
    in_hooks: bool = false,
    /// How many times in a row `before_run_end` hooks continued its run.
    continues: u8 = 0,

    /// What UIs learn of a subagent. Borrows from it.
    fn describe(self: *const Agent) protocol.Agent {
        const parent = self.parent.?;
        return .{
            .id = self.id,
            .parent = if (parent.parent == null) null else parent.id,
            .call = self.call,
            .name = self.name,
            .title = self.title,
        };
    }
};

const Streaming = struct {
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// `tool_call` messages.
    calls: std.ArrayList(protocol.Message) = .empty,

    fn clear(self: *Streaming, gpa: Allocator) void {
        self.thinking.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        for (self.calls.items) |call| call.deinit(gpa);
        self.calls.clearRetainingCapacity();
    }

    fn deinit(self: *Streaming, gpa: Allocator) void {
        self.clear(gpa);
        self.thinking.deinit(gpa);
        self.text.deinit(gpa);
        self.calls.deinit(gpa);
        self.* = undefined;
    }
};

/// A session that a worker gives back, and the agent it belongs to.
pub const Returned = struct { agent: *Agent, session: *Session };

/// A worker's answer to one of the returned session's jobs.
pub const Answer = struct { returned: Returned, event: Run.Event };

/// The agents of a tree, the root first. The first few take no heap memory,
/// so the list can always hold the root.
const Agents = struct {
    const inline_count = 8;

    first: [inline_count]*Agent,
    storage: std.heap.BufferFirstAllocator,
    list: std.ArrayList(*Agent),
    /// The list's memory can be in `first`, so the value must stay where `init`
    /// put it.
    pinned: *const Agents,

    /// Starts the list with the root, `first_agent`. The list takes more memory from `fallback`
    /// once it holds more than fit inline.
    fn init(self: *Agents, fallback: Allocator, first_agent: *Agent) void {
        self.* = .{ .first = undefined, .storage = undefined, .list = .empty, .pinned = self };
        self.storage = .init(std.mem.sliceAsBytes(&self.first), fallback);
        self.list.ensureTotalCapacityPrecise(self.allocator(), inline_count) catch unreachable;
        assert(self.storage.fixed_buffer_allocator.ownsPtr(@ptrCast(self.list.items.ptr)));
        self.list.appendAssumeCapacity(first_agent);
    }

    fn deinit(self: *Agents) void {
        self.list.deinit(self.allocator());
        self.* = undefined;
    }

    fn root(self: *const Agents) *Agent {
        assert(self.pinned == self);
        return self.list.items[0];
    }

    /// All agents in the order that they started, the root first.
    fn all(self: *const Agents) []const *Agent {
        assert(self.pinned == self);
        assert(self.list.items.len > 0);
        return self.list.items;
    }

    fn add(self: *Agents, agent: *Agent) Allocator.Error!void {
        assert(std.mem.findScalar(*Agent, self.list.items, agent) == null);
        try self.list.append(self.allocator(), agent);
    }

    /// Removes `agent`, which must not be the root. The root stays first.
    fn remove(self: *Agents, agent: *Agent) void {
        assert(self.pinned == self);
        const index = std.mem.findScalar(*Agent, self.list.items, agent).?;
        assert(index > 0);
        _ = self.list.orderedRemove(index);
    }

    /// The only allocator for `list`. Passing any other allocator would free
    /// memory in `first` on the heap.
    fn allocator(self: *Agents) Allocator {
        assert(self.pinned == self);
        return self.storage.allocator();
    }
};

/// The worker tasks that the loop started. Counts those that have not told
/// the loop that they ended.
const Workers = struct {
    group: std.Io.Group = .init,
    working: u32 = 0,

    /// Runs `function` on a new task. Fails when no task is free. The worker
    /// counts as working until `ended`.
    fn start(
        self: *Workers,
        io: std.Io,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) std.Io.ConcurrentError!void {
        try self.group.concurrent(io, function, args);
        self.working += 1;
    }

    /// Notes that a worker told the loop that it ended.
    fn ended(self: *Workers) void {
        assert(self.working > 0);
        self.working -= 1;
    }

    fn idle(self: Workers) bool {
        return self.working == 0;
    }

    /// Waits for the workers' tasks, once each one told that it ended.
    fn await(self: *Workers, io: std.Io) void {
        assert(self.idle());
        self.group.await(io) catch |err| switch (err) {
            error.Canceled => unreachable,
        };
    }
};

/// The dialogs that are open, oldest first.
const Dialogs = struct {
    open: std.ArrayList(Open) = .empty,

    /// `dialog` is a copy for the next UI that attaches.
    const Open = struct { dialog: dialogs.Dialog, handler: Core.DialogHandler };

    fn deinit(self: *Dialogs, gpa: Allocator) void {
        for (self.open.items) |open| open.dialog.deinit(gpa);
        self.open.deinit(gpa);
        self.* = undefined;
    }

    /// Keeps a copy of `dialog`.
    fn add(self: *Dialogs, gpa: Allocator, dialog: dialogs.Dialog, handler: Core.DialogHandler) !void {
        const copy = try wire.own(dialogs.Dialog, gpa, dialog);
        errdefer copy.deinit(gpa);
        try self.open.append(gpa, .{ .dialog = copy, .handler = handler });
    }

    fn index(self: *const Dialogs, id: u32) ?usize {
        for (self.open.items, 0..) |open, at| {
            if (open.dialog.id == id) return at;
        }
        return null;
    }

    /// Closes the dialog at `at` and returns its handler.
    fn remove(self: *Dialogs, gpa: Allocator, at: usize) Core.DialogHandler {
        const open = self.open.orderedRemove(at);
        open.dialog.deinit(gpa);
        return open.handler;
    }

    /// Why the newest dialog blocks the run. Null when none is open.
    fn blocked(self: *const Dialogs) ?protocol.Status.Reason {
        if (self.open.items.len == 0) return null;
        const top = self.open.items[self.open.items.len - 1];
        return if (top.handler.deliver == Core.confirmReply) .permission else .question;
    }

    /// Copies of the open dialogs. Leaves out those that memory does not hold.
    fn copies(self: *const Dialogs, gpa: Allocator) []const dialogs.Dialog {
        const list = gpa.alloc(dialogs.Dialog, self.open.items.len) catch return &.{};
        var copied: usize = 0;
        for (self.open.items) |open| {
            list[copied] = wire.own(dialogs.Dialog, gpa, open.dialog) catch continue;
            copied += 1;
        }
        return gpa.realloc(list, copied) catch list[0..copied];
    }
};

pub fn main(core: *Core, root: *Session) void {
    var root_agent: Agent = .{ .session = root };
    var buffer: [Core.max_queued][]const u8 = undefined;
    var self: Loop = .{
        .core = core,
        .queued = .initBuffer(&buffer),
        .problems = .{ .items = core.problems },
    };
    self.agents.init(core.gpa, &root_agent);
    defer self.agents.deinit();
    defer self.problems.deinit();
    for (core.startup_events) |event| self.sendNotice(event.kind, event.text);
    defer self.streaming.deinit(core.gpa);
    defer self.open_dialogs.deinit(core.gpa);
    defer actions.freeList(core.gpa, self.custom_actions);
    self.refreshCustomActions();
    self.publish();
    while (self.goesOn()) {
        const queues = .{ .requests = &core.inbox, .events = &core.events };
        const taken = core.doorbell.select(core.io, queues, null) catch |err| switch (err) {
            error.Canceled => unreachable,
        };
        const next = switch (taken) {
            .requests => |incoming| {
                self.handle(incoming);
                continue;
            },
            .timeout => unreachable,
            .events => |event| event,
        };
        switch (next) {
            .message => |message| {
                self.observe(message);
                self.send(message);
            },
            .attached => |attached| {
                defer attached.deinit(core.gpa);
                self.workers.ended();
                self.finishAttach(attached);
            },
            .done => |agent| {
                self.workers.ended();
                agent.in_hooks = false;
                if (agent.parent != null) {
                    self.settle(agent);
                } else {
                    self.calls.endRun(self.core.gpa);
                    self.finish();
                }
            },
            .started => |agent| {
                self.workers.ended();
                agent.in_hooks = false;
                if (agent.parent != null) {
                    self.beginChild(agent);
                } else {
                    const prompts = self.starting.?;
                    self.starting = null;
                    self.beginRun(prompts);
                }
            },
            .ending => |ending| {
                self.workers.ended();
                ending.agent.in_hooks = false;
                if (ending.agent.parent != null) {
                    self.continueChild(ending.agent, ending.prompts);
                } else {
                    self.continueWith(ending.prompts);
                }
            },
            .run => |answered| {
                self.workers.ended();
                self.restore(answered.returned);
                self.workerAnswered(answered.returned.agent, answered.event);
            },
            .batch => |returned| {
                self.workers.ended();
                self.restore(returned);
                self.workerAnswered(returned.agent, stepEnded(returned.agent));
            },
            .spawn => |spawn| self.startChild(spawn),
            .end => {
                self.ending = true;
                self.stop();
            },
            .action_ended => {
                self.functions -= 1;
                self.publish();
            },
            .delivered => self.deliveries -= 1,
            .stale => |serial| self.resync(serial),
            .marked => |serial| if (self.restarting == serial) {
                self.restarting = null;
                self.restart();
                self.wakeHeld();
            },
            .disconnected => |closed| {
                // Requests that the connection sent before it closed wait in
                // another queue.
                while (core.inbox.take(core.io)) |incoming| self.handle(incoming);
                self.forget(closed.serial);
                closed.forgotten.set(core.io);
            },
            .wake => |event| self.wake(event),
            .chosen => |agent| {
                defer core.gpa.free(agent);
                const selected: ?Core.Selection = selected: {
                    core.status_lock.lockUncancelable(core.io);
                    defer core.status_lock.unlock(core.io);
                    break :selected (core.sessionWith(agent) orelse break :selected null).selection;
                };
                if (selected) |now| self.announce(agent, now);
                self.checkModelAgain();
            },
            .rebound => {
                self.sendBindings();
                self.refreshCustomActions();
                self.publish();
            },
            .published => if (core.vars) |vars| {
                if (vars.changes(core.gpa) catch null) |text| self.send(.{ .vars = .{ .text = text } });
            },
            .activity => |text| {
                if (!self.running or text.len == 0) {
                    self.setActivityText(null);
                    core.gpa.free(text);
                } else {
                    self.setActivityText(text);
                }
            },
            .compacting => |now| {
                self.compacting = now;
                self.showActivity();
            },
            .models => |list| {
                self.replaceModels(list.entries, list.full_names, list.fallback);
                self.checkModelAgain();
            },
            .catalog => |state| {
                self.catalog = state;
                self.showActivity();
            },
            .trigger => |name| {
                defer core.gpa.free(name);
                _ = self.runNamedAction(name, "");
            },
            .sessions_listed => |listed| {
                self.workers.ended();
                switch (listed.result) {
                    .ok => |list| {
                        if (core.session_id.len > 0) {
                            for (list) |*entry| {
                                if (std.mem.eql(u8, entry.id, core.session_id)) entry.locked = false;
                            }
                        }
                        self.answer(listed.reply, .{ .list_sessions = list });
                    },
                    .err => |msg| {
                        defer core.gpa.free(msg);
                        self.failMessage(listed.reply, .session_failed, msg);
                    },
                }
            },
            .dialog_open => |open| self.openDialog(open.dialog, open.handler),
            .dialog_close => |id| if (self.open_dialogs.index(id)) |index| {
                const before = self.open_dialogs.blocked();
                _ = self.open_dialogs.remove(self.core.gpa, index);
                self.send(.{ .dialog_close = id });
                if (self.open_dialogs.blocked() != before) self.sendStatus();
            },
        }
    }
    self.workers.await(core.io);
    assert(self.agents.all().len == 1);
    self.calls.deinit(core.gpa);
    for (self.pending_events.items) |event| event.deinit(core.gpa);
    self.pending_events.deinit(core.gpa);
    if (self.activity_text) |text| core.gpa.free(text);
    self.clients.deinit(core.gpa);
}

/// Whether the loop takes more events. It ends once the work that it
/// waits for ended.
fn goesOn(self: *Loop) bool {
    if (!self.ending) return true;
    if (self.running or self.functions > 0 or self.deliveries > 0 or !self.workers.idle()) return true;
    if (self.agents.all().len > 1) return true;
    self.clients.close();
    return false;
}

/// Drops every reference to the connection `serial`.
fn forget(self: *Loop, serial: u32) void {
    self.clients.forget(self.core.gpa, serial);
    if (self.restarting == serial) {
        self.restarting = null;
        self.core.restart.?.cancel(self.core.restart.?.ctx);
        self.wakeHeld();
    }
}

/// Gives the client of `serial` its whole state again, after it missed messages.
fn resync(self: *Loop, serial: u32) void {
    const index = self.clients.uiIndex(serial) orelse return self.resyncSubscriber(serial);
    const ui = self.clients.uis.items[index];
    const before = self.clients.focus(ui);
    defer self.clients.unfocus(before);
    self.send(.resync);
    self.greet(ui);
    self.sendBindings();
    self.sendSession();
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
    self.announce(self.core.session_id, self.selection());
    if (self.core.vars) |vars| if (vars.snapshot(self.core.gpa)) |all| {
        if (all.len > 0) self.send(.{ .vars = .{ .text = all } }) else self.core.gpa.free(all);
    } else |_| {};
}

fn resyncSubscriber(self: *Loop, serial: u32) void {
    const index = self.clients.subscriberIndex(serial) orelse return;
    const peer = self.clients.subscribers.items[index];
    peer.send(.resync, .exempt);
    self.replayTo(peer);
}

/// Takes ownership of `text` and displays it instead of "Working".
fn setActivityText(self: *Loop, text: ?[]const u8) void {
    if (self.activity_text) |old| self.core.gpa.free(old);
    self.activity_text = text;
    self.showActivity();
}

/// Sends the status when the activity changed.
fn showActivity(self: *Loop) void {
    const wanted: ?protocol.Activity = switch (self.catalog) {
        .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
        .idle => if (self.compacting) .{
            .text = "Compacting",
        } else if (self.running) .{ .text = self.activity_text orelse "Working" } else null,
    };
    const next: ?Reported = if (wanted) |activity| .from(activity) else null;
    if (Reported.same(self.reported, next)) return;
    self.reported = next;
    self.sendStatus();
}

/// Tells the UI the current core status.
fn sendStatus(self: *Loop) void {
    self.send(.{ .status = self.status() catch return });
}

fn status(self: *Loop) error{OutOfMemory}!protocol.Status {
    var now: protocol.Status = .{ .blocked = self.open_dialogs.blocked() };
    if (self.run_started_ms) |ms| now.run = .{ .started_ms = ms };
    if (self.reported) |*shown| {
        now.activity = .{ .text = try self.core.gpa.dupe(u8, shown.text()), .progress = shown.progress };
    }
    return now;
}

/// The state of the session for a UI that attaches. Leaves out what memory
/// does not hold.
fn snapshot(self: *Loop) protocol.Attached {
    const gpa = self.core.gpa;
    var attached: protocol.Attached = .{ .session = self.describeSession() };
    attached.status = self.status() catch .{};
    attached.actions = actions.copyList(gpa, self.core.available) catch &.{};
    attached.usage = self.core.usageReport();
    attached.dialogs = self.open_dialogs.copies(gpa);
    attached.agents = self.describeAgents() catch &.{};
    attached.queue = queue: {
        const list = gpa.alloc([]const u8, self.queued.items.len) catch break :queue &.{};
        var copied: usize = 0;
        for (self.queued.items) |prompt| {
            list[copied] = gpa.dupe(u8, prompt) catch continue;
            copied += 1;
        }
        break :queue gpa.realloc(list, copied) catch list[0..copied];
    };
    return attached;
}

/// Copies of what UIs learn of each subagent, in the order that they started.
fn describeAgents(self: *Loop) Allocator.Error![]const protocol.Agent {
    const gpa = self.core.gpa;
    const subagents = self.agents.all()[1..];
    const list = try gpa.alloc(protocol.Agent, subagents.len);
    var made: usize = 0;
    errdefer {
        for (list[0..made]) |agent| agent.deinit(gpa);
        gpa.free(list);
    }
    for (subagents) |agent| {
        list[made] = try wire.own(protocol.Agent, gpa, agent.describe());
        made += 1;
    }
    return list;
}

/// Tells the UI that a run started now.
fn showRun(self: *Loop) void {
    const now = std.Io.Clock.real.now(self.core.io).toMilliseconds();
    self.run_started_ms = now;
    self.sendStatus();
}

/// Tracks the active tool call from its messages so actions route
/// without locking.
fn observe(self: *Loop, message: protocol.Message) void {
    switch (message) {
        .tool_start => |start| {
            self.calls.start(self.core.gpa, start) catch return;
            self.publish();
        },
        .tool_output => |output| self.calls.show(self.core.gpa, output.call_id, output.text),
        .tool_result => |result| if (self.calls.end(self.core.gpa, result.call_id)) self.publish(),
        // Only the root session's reply sends deltas.
        .thinking_delta => |delta| self.streaming.thinking.appendSlice(self.core.gpa, delta) catch return,
        .text_delta => |delta| self.streaming.text.appendSlice(self.core.gpa, delta) catch return,
        .tool_call => |call| {
            const gpa = self.core.gpa;
            if (call.parent != null) return self.calls.nest(gpa, call.id);
            const copy: protocol.Message = .{ .tool_call = wire.own(@TypeOf(call), gpa, call) catch return };
            self.streaming.calls.append(gpa, copy) catch copy.deinit(gpa);
        },
        else => {},
    }
}

/// Shows the dialog, which the loop owns, and keeps it open until it
/// is answered or closed, also while no UI is attached. Tells its handler
/// that it was cancelled when the loop stops.
fn openDialog(self: *Loop, dialog: dialogs.Dialog, handler: Core.DialogHandler) void {
    const gpa = self.core.gpa;
    show: {
        if (self.stopping) break :show;
        const before = self.open_dialogs.blocked();
        self.open_dialogs.add(gpa, dialog, handler) catch break :show;
        self.send(.{ .dialog_open = dialog });
        if (self.open_dialogs.blocked() != before) self.sendStatus();
        return;
    }
    const id = dialog.id;
    dialog.deinit(gpa);
    self.deliver(handler, .{ .id = id, .answer = .cancel });
}

/// Stops the subagent `top` and the agents below it. Its parent gets its reply.
fn stopAgent(self: *Loop, top: *Agent) void {
    assert(top.parent != null);
    for (self.agents.all()[1..]) |agent| {
        if (below(agent, top)) agent.abort.?.set(self.core.io);
    }
    // An interrupt can end an agent and the agents above it, so each one is looked up again.
    while (self.nextToInterrupt(top)) |agent| _ = self.advance(agent, .interrupt);
}

fn nextToInterrupt(self: *Loop, top: *Agent) ?*Agent {
    for (self.agents.all()[1..]) |agent| {
        if (!below(agent, top)) continue;
        const run = agent.run orelse continue;
        if (agent.session != null and !run.interrupted) return agent;
    }
    return null;
}

/// Whether `agent` is `top` or one of the agents that `top` started.
fn below(agent: *const Agent, top: *const Agent) bool {
    var at: ?*const Agent = agent;
    while (at) |node| : (at = node.parent) {
        if (node == top) return true;
    }
    return false;
}

/// Gives owned `dialog_reply` to `handler`. The loop ends only after each
/// handler that is not its own handled its reply.
fn deliver(self: *Loop, handler: Core.DialogHandler, dialog_reply: dialogs.Reply) void {
    const core = self.core;
    defer dialog_reply.deinit(core.gpa);
    if (Core.native(handler)) {
        handler.deliver(handler.ctx, dialog_reply, .nobody) catch return self.sendNotice(.err, "out of memory");
        return;
    }
    handler.deliver(handler.ctx, dialog_reply, core.endedDelivery()) catch
        return self.sendNotice(.err, "out of memory");
    self.deliveries += 1;
}

/// Cancels and closes every open dialog.
fn cancelDialogs(self: *Loop) void {
    const before = self.open_dialogs.blocked();
    for (self.open_dialogs.open.items) |open| {
        const id = open.dialog.id;
        open.dialog.deinit(self.core.gpa);
        self.deliver(open.handler, .{ .id = id, .answer = .cancel });
        self.send(.{ .dialog_close = id });
    }
    self.open_dialogs.open.clearRetainingCapacity();
    if (before != null) self.sendStatus();
}

fn refreshCustomActions(self: *Loop) void {
    const core = self.core;
    const caller = core.caller orelse return;
    const list_fn = caller.list orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const listed = list_fn(caller.ctx, arena_state.allocator()) catch return;
    if (actions.sameList(listed, self.custom_actions)) return;
    const copy = actions.copyList(core.gpa, listed) catch return;
    actions.freeList(core.gpa, self.custom_actions);
    self.custom_actions = copy;
}

/// Contextual core and tool actions that can run now: those of the running
/// call, then `recall` and `interrupt` or `compact`.
fn coreAvailable(self: *Loop, buffer: []actions.Available) []const actions.Available {
    var count: usize = 0;
    if (self.calls.newest()) |call| for (call.actions) |action| {
        if (count == buffer.len - 2) break;
        buffer[count] = action;
        count += 1;
    };
    if (self.selection().isNone()) {
        if (self.functions > 0) {
            buffer[count] = actions.interrupt;
            count += 1;
        }
        return buffer[0..count];
    }
    if (self.queued.items.len > 0) {
        buffer[count] = actions.recall;
        count += 1;
    }
    buffer[count] = if (self.running or self.functions > 0) actions.interrupt else actions.compact;
    count += 1;
    return buffer[0..count];
}

/// Tells the core and the UI which actions can run now.
fn publish(self: *Loop) void {
    const core = self.core;
    var buffer: [16]actions.Available = undefined;
    const builtin = self.coreAvailable(&buffer);
    const custom = self.custom_actions;
    const builtin_same = core.core_actions == builtin.len and
        actions.sameList(builtin, core.available[0..core.core_actions]);
    const custom_same = actions.sameList(custom, core.available[core.core_actions..]);
    if (builtin_same and custom_same) return;

    const copy = actions.copyConcat(core.gpa, builtin, custom) catch return;
    {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        actions.freeList(core.gpa, core.available);
        core.available = copy;
        core.core_actions = builtin.len;
    }
    self.sendActions();
}

fn sendActions(self: *Loop) void {
    const copy = actions.copyList(self.core.gpa, self.core.available) catch return;
    self.send(.{ .actions = copy });
}

fn sendBindings(self: *Loop) void {
    if (self.bindingsMessage()) |message| self.send(message);
}

/// The key bindings for the UI, or null when memory runs out.
fn bindingsMessage(self: *Loop) ?protocol.Message {
    const gpa = self.core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = self.core.bindings.snapshot(arena) catch return null;
    const list = gpa.alloc(protocol.Binding, all.len) catch return null;
    var made: usize = 0;
    for (all, list) |binding, *out| {
        const key = actions.spell(gpa, binding.key) catch break;
        const name = gpa.dupe(u8, binding.action) catch {
            gpa.free(key);
            break;
        };
        const args = gpa.dupe(u8, binding.args_json) catch {
            gpa.free(key);
            gpa.free(name);
            break;
        };
        out.* = .{ .key = key, .action = name, .args = args };
        made += 1;
    }
    if (made < list.len) {
        (protocol.Message{ .bindings = list[0..made] }).deinit(gpa);
        return null;
    }
    return .{ .bindings = list };
}

/// Runs the action `name` of the core with the arguments `args_json`,
/// which may be empty. Returns false when it cannot run now.
fn runAction(self: *Loop, name: []const u8, args_json: []const u8) bool {
    const core = self.core;
    if (std.mem.eql(u8, name, actions.interrupt.name)) return self.interrupt();
    if (std.mem.eql(u8, name, actions.recall.name)) {
        if (self.queued.items.len == 0) return false;
        self.returnQueued();
        self.publish();
        return true;
    }
    if (std.mem.eql(u8, name, actions.compact.name)) {
        if (self.running or self.stopping or self.selection().isNone()) return false;
        return self.startCompact(args_json);
    }
    const call = self.calls.newest() orelse return false;
    for (call.actions, 0..) |action, index| {
        if (!std.mem.eql(u8, action.name, name)) continue;
        const put = core.actions.putUncancelable(core.io, &.{@intCast(index)}, 0) catch 0;
        return put == 1;
    }
    return false;
}

/// Ends the run and stops the functions of actions. False when neither runs.
fn interrupt(self: *Loop) bool {
    const core = self.core;
    if (!self.running and self.functions == 0) return false;
    if (self.functions > 0) if (core.caller) |caller| caller.stop(caller.ctx);
    if (self.running) {
        core.root.abort.set(core.io);
        self.interruptOne(self.agents.root());
    }
    return true;
}

const ActionRun = enum { ran, unknown, busy };

fn runNamedAction(self: *Loop, name: []const u8, args_json: []const u8) ActionRun {
    if (self.runAction(name, args_json)) return .ran;
    const core = self.core;
    const caller = core.caller orelse return .unknown;
    const lookup = caller.lookup orelse return .unknown;
    const function = lookup(caller.ctx, name) orelse return .unknown;
    caller.call(caller.ctx, function, args_json, core.endedAction()) catch return .busy;
    self.functions += 1;
    self.publish();
    return .ran;
}

fn handle(self: *Loop, incoming: connection.Incoming) void {
    const request = incoming.request;
    const reply: Reply = .{ .id = request.id, .to = incoming.from };
    self.clients.add(self.core.gpa, reply.to.serial) catch {
        request.deinit(self.core.gpa);
        const refused: protocol.Response = .{ .id = reply.id, .outcome = .{ .err = .{ .code = .busy } } };
        return reply.to.send(.{ .response = refused }, .exempt);
    };
    switch (request.method) {
        .run_action, .dialog_reply => if (!self.clients.isAttached(incoming.from)) {
            request.deinit(self.core.gpa);
            return self.fail(reply, .not_attached);
        },
        .restart, .stop => if (!self.clients.isPrimary(incoming.from)) {
            return self.fail(reply, if (self.clients.isPending(incoming.from)) .busy else .not_primary);
        },
        else => {},
    }
    switch (request.method) {
        .attach => |ui| self.attach(reply, ui),
        .restart => {
            if (self.busy()) return self.fail(reply, .busy);
            if (self.core.restart == null) return self.fail(reply, .restart_failed);
            // The UI attaches again, to the new core or to this one when
            // the restart fails. The restart runs once the UI has the
            // response.
            self.answer(reply, .restart);
            self.clients.removeUi(reply.to.serial);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.restarting = reply.to.serial;
            reply.to.mark();
        },
        .detach => self.detach(reply),
        .subscribe => |id| {
            if (!std.mem.eql(u8, id, self.core.session_id)) {
                self.core.gpa.free(id);
                return self.fail(reply, .unknown_agent);
            }
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.clients.subscribe(self.core.gpa, reply.to, id) catch return self.fail(reply, .busy);
            self.answer(reply, .subscribe);
            self.replayTo(reply.to);
        },
        .unsubscribe => |id| {
            defer self.core.gpa.free(id);
            if (!std.mem.eql(u8, id, self.core.session_id)) return self.fail(reply, .unknown_agent);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.answer(reply, .unsubscribe);
        },
        .stop => {
            self.answer(reply, .stop);
            self.clients.removeUi(reply.to.serial);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.stop();
        },
        .run_action => |action| {
            defer self.core.gpa.free(action.name);
            defer self.core.gpa.free(action.args.text);
            switch (self.runNamedAction(action.name, action.args.text)) {
                .ran => self.answer(reply, .run_action),
                .busy => self.fail(reply, .busy),
                .unknown => self.fail(reply, .unknown_action),
            }
        },
        .dialog_reply => |dialog_reply| {
            const index = self.open_dialogs.index(dialog_reply.id) orelse {
                dialog_reply.deinit(self.core.gpa);
                return self.fail(reply, .unknown_action);
            };
            const before = self.open_dialogs.blocked();
            const handler = self.open_dialogs.remove(self.core.gpa, index);
            self.answer(reply, .dialog_reply);
            self.send(.{ .dialog_close = dialog_reply.id });
            if (self.open_dialogs.blocked() != before) self.sendStatus();
            self.deliver(handler, dialog_reply);
        },
        .list_sessions => |params| self.listSessions(reply, params.all),
        .new_session => self.newSession(reply),
        .switch_session => |target| self.switchSession(reply, target.id, target.cwd),
        // Only the shims ask, on the socket of the core.
        .sandbox_run => {
            request.deinit(self.core.gpa);
            self.fail(reply, .unsupported);
        },
        .submit => |prompt| self.submit(reply, prompt),
        .interrupt => |id| {
            defer self.core.gpa.free(id);
            if (std.mem.eql(u8, id, self.core.root.agentId())) {
                self.answer(reply, .interrupt);
                _ = self.interrupt();
                return;
            }
            const agent = self.agentWith(id) orelse return self.fail(reply, .unknown_agent);
            self.answer(reply, .interrupt);
            self.stopAgent(agent);
        },
        .set_model => |selected| {
            defer self.core.gpa.free(selected.agent);
            defer self.core.gpa.free(selected.model);
            self.pick(reply, .set_model, selected.agent, selected.model, null);
        },
        .set_thinking => |selected| {
            defer self.core.gpa.free(selected.agent);
            self.pick(reply, .set_thinking, selected.agent, null, selected.level);
        },
    }
}

/// Whether a prompt runs or waits, or a job or a subagent runs. A new core
/// cannot go on with them.
fn busy(self: *Loop) bool {
    const jobs_run = if (self.core.jobs) |jobs| jobs.running() > 0 else false;
    return self.running or self.queued.items.len > 0 or jobs_run or self.agents.all().len > 1;
}

/// Replaces the core, or tells why it cannot.
fn restart(self: *Loop) void {
    var buffer: [128]u8 = undefined;
    const replace = self.core.restart.?;
    if (self.busy()) {
        replace.cancel(replace.ctx);
        return self.sendNotice(.err, "cannot restart: busy");
    }
    const current = self.selection();
    const model = if (current.isNone()) null else self.core.full_names[current.model];
    const err = replace.run(replace.ctx, self.core.session_id, model, current.wanted);
    self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
}

fn selection(self: *Loop) Core.Selection {
    return self.core.selectionOf(&self.core.root);
}

fn selectable(self: *Loop, index: usize) bool {
    return self.core.usable(&self.core.models[index]);
}

/// Takes the place of the models with `entries`, as `Core.replaceModels` says.
fn replaceModels(
    self: *Loop,
    entries: []const models.Entry,
    full_names: []const []const u8,
    fallback: []const u8,
) void {
    const core = self.core;
    if (entries.len > std.math.maxInt(u16)) return self.sendNotice(.err, "the new list has too many models");
    const old_name, const kept, const selected = swap: {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        const given = if (models.indexOf(entries, fallback)) |at| if (core.usable(&entries[at])) at else null else null;
        const usable = given orelse for (entries, 0..) |*entry, at| {
            if (core.usable(entry)) break at;
        } else null;
        const root_name = nameOf(core, core.root.selection);
        const kept = keptIndex(core, entries, full_names, root_name);
        const root_index = kept orelse usable orelse break :swap .{ root_name, kept, null };
        for (core.sessions.items) |session| {
            const now = session.selection;
            const at = keptIndex(core, entries, full_names, nameOf(core, now)) orelse usable orelse root_index;
            session.selection = .{
                .model = @intCast(at),
                .level = models.clamp(&entries[at], now.wanted),
                .wanted = now.wanted,
            };
        }
        core.models = entries;
        core.full_names = full_names;
        break :swap .{ root_name, kept, core.root.selection };
    };
    const now = selected orelse return self.sendNotice(.err, "the new list of models has none that can be used");
    if (kept == null and old_name.len > 0) {
        var buffer: [512]u8 = undefined;
        self.sendNotice(
            .err,
            std.mem.print(
                &buffer,
                "the model {s} is not known any more; using {s}",
                .{ old_name, full_names[now.model] },
            ) catch "the model is not known any more",
        );
    }
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
    self.announce(core.session_id, now);
    self.publish();
}

/// The full name of the model of `selected`, or empty for none.
fn nameOf(core: *const Core, selected: Core.Selection) []const u8 {
    return if (selected.isNone()) "" else core.full_names[selected.model];
}

/// The index in `entries` of the model named `name`. Null when it has none
/// or its provider is not available. A model whose catalog has not come
/// yet keeps waiting.
fn keptIndex(
    core: *const Core,
    entries: []const models.Entry,
    full_names: []const []const u8,
    name: []const u8,
) ?usize {
    for (full_names, entries, 0..) |full_name, *entry, at| {
        if (std.mem.eql(u8, full_name, name)) return if (core.providerOf(entry) != null) at else null;
    }
    return null;
}

/// Selects `model`, `level` or both for `agent`, tells the UIs and then
/// answers the request that asked for it.
fn pick(
    self: *Loop,
    reply: Reply,
    method: std.meta.Tag(Request.Method),
    agent: []const u8,
    model: ?[]const u8,
    level: ?models.Level,
) void {
    const selected = self.core.pick(agent, model, level) catch |err| return self.fail(reply, switch (err) {
        error.UnknownAgent => .unknown_agent,
        error.UnknownModel, error.AmbiguousModel, error.ProviderUnavailable => .unknown_model,
        error.NoModel => .no_model,
    });
    self.announce(agent, selected);
    self.answer(reply, .done(method));
}

/// Tells the UIs of the selection of `agent`.
fn announce(self: *Loop, agent: []const u8, selected: Core.Selection) void {
    if (selected.isNone()) return;
    const gpa = self.core.gpa;
    const entry = &self.core.models[selected.model];
    const id = gpa.dupe(u8, agent) catch return;
    const model = gpa.dupe(u8, self.core.full_names[selected.model]) catch return gpa.free(id);
    const level = if (models.reasons(entry)) selected.level else null;
    self.send(.{ .selection = .{ .agent = id, .model = model, .level = level } });
}

/// Replays session history, queued prompts, and active run state to the UI.
fn replay(self: *Loop) void {
    self.send(.replay_start);
    defer self.send(.replay_end);
    self.replayFile() catch |err| {
        var text: [128]u8 = undefined;
        self.sendNotice(
            .err,
            std.mem.print(&text, "cannot show the earlier conversation: {t}", .{err}) catch unreachable,
        );
    };
    const gpa = self.core.gpa;
    for (self.pending_events.items) |event| {
        const copy = wire.own(
            @FieldType(protocol.Message, "event"),
            gpa,
            .{ .source = event.source, .text = event.text },
        ) catch continue;
        self.send(.{ .event = copy });
    }
    const streaming = &self.streaming;
    if (streaming.thinking.items.len > 0) {
        self.send(.{ .thinking_delta = gpa.dupe(u8, streaming.thinking.items) catch return });
    }
    if (streaming.text.items.len > 0) {
        self.send(.{ .text_delta = gpa.dupe(u8, streaming.text.items) catch return });
    }
    for (streaming.calls.items) |call| {
        const shown = call.tool_call;
        self.send(.{ .tool_call = wire.own(@TypeOf(shown), gpa, shown) catch return });
    }
    for (self.calls.running.items) |call| {
        if (call.nested) continue;
        const start: @FieldType(protocol.Message, "tool_start") = .{
            .call_id = call.id,
            .started_ms = call.started_ms,
            .actions = call.actions,
        };
        self.send(.{ .tool_start = wire.own(@TypeOf(start), gpa, start) catch return });
        if (call.output.items.len == 0) continue;
        const output: @FieldType(protocol.Message, "tool_output") = .{ .call_id = call.id, .text = call.tail() };
        self.send(.{ .tool_output = wire.own(@TypeOf(output), gpa, output) catch return });
    }
}

fn replayFile(self: *Loop) !void {
    const span = trace.begin("session.replay");
    defer span.end();
    const core = self.core;
    const gpa = core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = (try core.readEarlier(arena)) orelse return;
    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path) |record| switch (record) {
        .user => |user| self.send(.{ .user_message = try gpa.dupe(u8, user.text) }),
        .assistant => |assistant| {
            if (assistant.thinking.len > 0) self.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) self.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |call| {
                const raw: journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => {
                        try hidden.append(arena, call.id);
                        continue;
                    },
                };
                self.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = call.id,
                    .name = shown.name orelse call.name,
                    .summary = shown.summary,
                    .expanded = shown.expanded,
                }) });
            }
        },
        .tool_result => |result| {
            for (hidden.items) |id| {
                if (std.mem.eql(u8, id, result.call_id)) break;
            } else self.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                .call_id = result.call_id,
                .is_error = result.is_error,
                .summary = result.summary,
                .expanded = result.expanded,
            }) });
        },
        .event => |event| self.send(
            .{
                .event = try wire.own(
                    @FieldType(protocol.Message, "event"),
                    gpa,
                    .{ .source = event.source, .text = event.text },
                ),
            },
        ),
        .compaction => |done| {
            var buffer: [64]u8 = undefined;
            self.sendNotice(.info, compaction.describe(&buffer, done.tokens_before, done.tokens_after));
        },
        .selection, .usage => {},
    };
}

/// Answers after the ui_attach hooks ran. The messages for the UI that
/// come meanwhile follow the response.
fn attach(self: *Loop, reply: Reply, request: @FieldType(Request.Method, "attach")) void {
    const core = self.core;
    const gpa = core.gpa;
    const id = reply.id;
    const refused: ?protocol.Response.Error.Code = if (request.version != protocol.version)
        .incompatible
    else if (self.clients.isAttached(reply.to))
        .already_attached
    else
        null;
    if (refused) |code| {
        (Request{ .id = id, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, code);
    }
    const seq = self.clients.queueAttach(gpa, id, reply.to) catch {
        (Request{ .id = id, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, .busy);
    };
    if (request.options.text.len > 0 or request.actions.len > 0) {
        const hooks: Core.Attach = .{
            .seq = seq,
            .name = request.name,
            .options = request.options.text,
            .actions = request.actions,
        };
        if (self.workers.start(core.io, Core.attachWorker, .{ core, hooks })) {
            return;
        } else |err| switch (err) {
            // Without a task, the UI attaches without the hooks.
            error.ConcurrencyUnavailable => {},
        }
    }
    defer (Request{ .id = id, .method = .{ .attach = request } }).deinit(gpa);
    self.finishAttach(.{
        .seq = seq,
        .arena = null,
        .name = request.name,
        .options = request.options.text,
        .actions = request.actions,
    });
}

/// Sends the core's state to `ui`, which resyncs.
fn greet(self: *Loop, ui: Peer) void {
    self.sendStatus();
    const gpa = self.core.gpa;
    for (self.queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
    if (self.clients.isSubscriber(ui)) self.replayTo(ui);
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
    self.sendEvents();
    self.sendActions();
}

/// Sends the notices and the returned prompts that wait for a UI.
fn sendEvents(self: *Loop) void {
    if (self.clients.returned) |text| {
        self.clients.returned = null;
        self.send(.{ .prompts_returned = .{ .count = 0, .text = text } });
    }
    for (self.problems.items) |problem| self.sendNotice(problem.kind, problem.text);
    for (self.clients.unseen.items) |notice| self.send(.{ .notice = notice });
    self.clients.unseen.clearRetainingCapacity();
}

/// Registers the default keys of the actions of the UI, replies to its
/// attach with its options and the bindings, then attaches it. No-op if it
/// is no longer pending.
fn finishAttach(self: *Loop, attached: Core.Attached) void {
    const gpa = self.core.gpa;
    const pending = self.clients.takeAttach(attached.seq) orelse return;
    self.core.bindings.bindUi(attached.name, attached.actions) catch |err| switch (err) {
        // The UI attaches without the default keys of its actions.
        error.OutOfMemory => {},
    };
    self.clients.uis.ensureUnusedCapacity(gpa, 1) catch {
        pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .busy } } } }, .exempt);
        return;
    };
    var reply = self.snapshot();
    reply.options = .{ .text = gpa.dupe(u8, attached.options) catch "" };
    const outcome: protocol.Response.Outcome = .{ .result = .{ .attach = reply } };
    pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = outcome } }, .exempt);
    if (self.bindingsMessage()) |bindings| pending.peer.send(bindings, .exempt);
    self.clients.uis.appendAssumeCapacity(pending.peer);
    const before = self.clients.focus(pending.peer);
    defer self.clients.unfocus(before);
    self.sendEvents();
    for (attached.notes) |note| self.sendNotice(note.kind, note.text);
}

/// A copy of the session for a UI. Empty when memory runs out, because
/// the attach must still get its answer.
fn describeSession(self: *Loop) protocol.Session {
    const gpa = self.core.gpa;
    const selected = self.selection();
    const entry: ?*const models.Entry = if (selected.isNone()) null else &self.core.models[selected.model];
    const name = if (selected.isNone()) "" else self.core.full_names[selected.model];
    const model = gpa.dupe(u8, name) catch return .{ .model = "", .cwd = "" };
    const cwd = gpa.dupe(u8, self.core.cwd) catch {
        gpa.free(model);
        return .{ .model = "", .cwd = "" };
    };
    const id = gpa.dupe(u8, self.core.session_id) catch "";
    return .{
        .id = id,
        .model = model,
        .level = if (entry) |known| if (models.reasons(known)) selected.level else null else null,
        .cwd = cwd,
        .models = self.choices() catch &.{},
        .vars = .{ .text = if (self.core.vars) |vars| vars.snapshot(gpa) catch "" else "" },
    };
}

/// The models that can be selected, with their levels, in `gpa`.
fn choices(self: *Loop) Allocator.Error![]const protocol.Session.Choice {
    const gpa = self.core.gpa;
    var list: std.ArrayList(protocol.Session.Choice) = .empty;
    errdefer {
        for (list.items) |choice| {
            gpa.free(choice.name);
            gpa.free(choice.levels);
        }
        list.deinit(gpa);
    }
    for (self.core.models, 0..) |*entry, index| {
        if (!self.selectable(index)) continue;
        var levels: std.ArrayList(models.Level) = .empty;
        defer levels.deinit(gpa);
        if (models.reasons(entry)) {
            for (std.enums.values(models.Level)) |level| {
                if (entry.levels.get(level) != null) try levels.append(gpa, level);
            }
        }
        const name = try gpa.dupe(u8, self.core.full_names[index]);
        errdefer gpa.free(name);
        try list.append(gpa, .{ .name = name, .levels = try levels.toOwnedSlice(gpa), .cost = entry.cost });
    }
    return list.toOwnedSlice(gpa);
}

fn detach(self: *Loop, reply: Reply) void {
    if (self.clients.pendingIndex(reply.to.serial)) |index| self.clients.dropAttach(index);
    self.clients.removeUi(reply.to.serial);
    self.clients.unsubscribe(self.core.gpa, reply.to.serial);
    reply.to.send(.{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } }, .exempt);
}

/// Displays an event to the user and delivers it to the model per `raise`.
fn wake(self: *Loop, event: provider.Event) void {
    const gpa = self.core.gpa;
    if (event.dupe(gpa)) |shown| {
        self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
    } else |_| {}
    if (self.stopping) return event.deinit(gpa);
    self.pending_events.append(gpa, event) catch return event.deinit(gpa);
    self.wakeHeld();
}

/// Starts a run for the events that wait, when the core is free. Events
/// wait while the answer to a restart is on its way, so the restart finds
/// the core idle.
fn wakeHeld(self: *Loop) void {
    if (self.pending_events.items.len == 0 or self.running or self.waiting_for_user) return;
    if (self.restarting != null or self.selection().isNone()) return;
    self.showRun();
    self.startRun(.{}, false);
}

/// Starts a run with `prompts`. A run that `continues` the one before
/// skips the `run_start` hooks.
fn startRun(self: *Loop, prompts: Core.Prompts, continues: bool) void {
    assert(!self.running);
    assert(self.agents.root().run == null);
    const core = self.core;
    const gpa = core.gpa;
    self.setActivityText(null);
    core.root.abort.reset();
    self.waited = blk: {
        const now = self.selection();
        if (now.isNone() or !core.models[now.model].pending) {
            break :blk null;
        }

        break :blk gpa.dupe(u8, core.full_names[now.model]) catch null;
    };
    self.agents.root().session.?.run_context = .{ .waited = self.waited, .prompt_arena = .init(gpa) };
    self.agents.root().run = .{ .max_retries = self.core.retry.max_retries };
    self.running = true;
    self.publish();
    self.showActivity();
    const root = self.agents.root();
    if (!continues and core.registry.hasRunStart()) {
        if (self.workers.start(core.io, workStart, .{ core, root, root.session.?.metadata() })) {
            self.starting = prompts;
            root.in_hooks = true;
            return;
        } else |_| {}
    }
    self.beginRun(prompts);
}

/// Sends the first request of the run that `startRun` set up.
fn beginRun(self: *Loop, prompts: Core.Prompts) void {
    self.agents.root().session.?.out = self.ownSink();
    self.addInput(prompts) catch {
        self.endRun(self.agents.root(), .out_of_memory);
        return;
    };
    _ = self.advance(self.agents.root(), if (self.core.root.abort.isSet()) .interrupt else null);
}

/// Takes ownership of `self.held` and `prompts`.
fn addInput(self: *Loop, prompts: Core.Prompts) !void {
    self.addEvents(self.agents.root()) catch |err| {
        for (prompts.items()) |prompt| self.core.gpa.free(prompt);
        return err;
    };
    try self.agents.root().session.?.addPrompts(prompts.items());
}

/// Adds the events that wait for `agent` to its session's history.
fn addEvents(self: *Loop, agent: *Agent) !void {
    const gpa = self.core.gpa;
    const waiting = self.eventsFor(agent);
    defer waiting.clearRetainingCapacity();
    for (waiting.items, 0..) |event, index| {
        agent.session.?.addEvent(event) catch |err| {
            for (waiting.items[index + 1 ..]) |rest| rest.deinit(gpa);
            return err;
        };
    }
}

fn eventsFor(self: *Loop, agent: *Agent) *std.ArrayList(provider.Event) {
    return if (agent.parent == null) &self.pending_events else &agent.events;
}

/// Takes the session of `spawn` and starts its run. Its reply wakes the
/// agent that started it.
fn startChild(self: *Loop, spawn: *Core.Spawn) void {
    const core = self.core;
    if (self.stopping) return answerSpawn(core, spawn, .stopping);
    if (self.agents.all().len - 1 >= core.limits.subagents) return answerSpawn(core, spawn, .full);
    const session = spawn.session;
    const child = core.gpa.create(Agent) catch return answerSpawn(core, spawn, .out_of_memory);
    const id = session.id.?;
    const parent = if (session.caller) |caller| self.agentWith(caller).? else self.agents.root();
    child.* = .{
        .session = session,
        .id = id,
        .call = session.call_id,
        .name = session.agent.?.name,
        .title = session.title,
        .abort = &session.abort,
        .parent = parent,
    };
    const added = wire.own(protocol.Agent, core.gpa, child.describe()) catch {
        core.gpa.destroy(child);
        return answerSpawn(core, spawn, .out_of_memory);
    };
    const end_id = core.gpa.dupe(u8, id) catch {
        added.deinit(core.gpa);
        core.gpa.destroy(child);
        return answerSpawn(core, spawn, .out_of_memory);
    };
    child.end = .{ .agent_end = end_id };
    self.agents.add(child) catch {
        added.deinit(core.gpa);
        core.gpa.free(end_id);
        core.gpa.destroy(child);
        return answerSpawn(core, spawn, .out_of_memory);
    };
    child.parent.?.children += 1;
    self.send(.{ .agent_start = added });
    answerSpawn(core, spawn, .started);
    // A stop can come while the parent's call starts this agent.
    if (parent.abort) |stopped| if (stopped.isSet()) {
        session.abort.set(core.io);
        return self.settle(child);
    };
    self.runChild(child, false);
}

fn answerSpawn(core: *Core, spawn: *Core.Spawn, outcome: Core.Spawn.Outcome) void {
    spawn.outcome = outcome;
    spawn.answered.set(core.io);
}

/// The subagent with the id `id`.
fn agentWith(self: *Loop, id: []const u8) ?*Agent {
    for (self.agents.all()[1..]) |agent| {
        if (std.mem.eql(u8, agent.id, id)) return agent;
    }
    return null;
}

/// Starts a run of a subagent. A run that `continues` the one before skips
/// the `run_start` hooks.
fn runChild(self: *Loop, agent: *Agent, continues: bool) void {
    const core = self.core;
    const session = agent.session.?;
    agent.run = .{ .max_retries = core.retry.max_retries };
    session.run_context = .{ .waited = null, .prompt_arena = .init(core.gpa) };
    if (continues) return self.beginChild(agent);
    agent.continues = 0;
    if (core.registry.hasRunStart()) {
        if (self.workers.start(core.io, workStart, .{ core, agent, session.metadata() })) {
            agent.in_hooks = true;
            return;
        } else |_| {}
    }
    self.beginChild(agent);
}

/// Sends the first request of the run that `runChild` set up.
fn beginChild(self: *Loop, agent: *Agent) void {
    const session = agent.session.?;
    session.out = self.ownSink();
    _ = self.advance(agent, if (session.abort.isSet()) .interrupt else null);
}

/// Whether a subagent may run again.
fn mayRunAgain(self: *const Loop, agent: *const Agent) bool {
    return !self.stopping and !agent.out_of_memory and !agent.session.?.abort.isSet();
}

/// Runs an agent again for the events that wait for it, or ends it once its
/// run and the agents that it started ended. Not for the root.
fn settle(self: *Loop, agent: *Agent) void {
    assert(agent.parent != null);
    if (agent.run != null or agent.in_hooks) return;
    if (self.mayRunAgain(agent) and agent.events.items.len > 0) return self.runChild(agent, false);
    if (agent.children > 0) return;
    self.endChild(agent);
}

/// Continues the run of a subagent with the events that wait for it, then
/// with the prompts of `before_run_end` hooks, or runs the `run_end` hooks.
fn endChildRun(self: *Loop, agent: *Agent) void {
    if (self.mayRunAgain(agent) and agent.events.items.len > 0) return self.runChild(agent, true);
    if (self.askBeforeEnd(agent)) return;
    self.runEndHooks(agent);
}

/// Continues the run of a subagent with `prompts`, or ends it when there are
/// none. Takes ownership of `prompts`.
fn continueChild(self: *Loop, agent: *Agent, prompts: Core.Prompts) void {
    const gpa = self.core.gpa;
    if (prompts.len == 0 or !self.mayRunAgain(agent)) {
        for (prompts.items()) |prompt| gpa.free(prompt);
        if (self.mayRunAgain(agent) and agent.events.items.len > 0) return self.runChild(agent, true);
        return self.runEndHooks(agent);
    }
    agent.continues += 1;
    agent.session.?.addPrompts(prompts.items()) catch {
        agent.out_of_memory = true;
        return self.runEndHooks(agent);
    };
    self.runChild(agent, true);
}

fn endChild(self: *Loop, agent: *Agent) void {
    const gpa = self.core.gpa;
    const parent = agent.parent.?;
    const reply: ?provider.Event = if (self.stopping) null else replyEvent(gpa, agent) catch reply: {
        self.sendNotice(.err, "out of memory; the reply of a subagent was lost");
        break :reply null;
    };
    for (agent.events.items) |event| event.deinit(gpa);
    agent.events.deinit(gpa);
    self.send(agent.end.?);
    self.agents.remove(agent);
    agent.session.?.destroy();
    gpa.destroy(agent);
    parent.children -= 1;
    if (reply) |event| return self.wakeAgent(parent, event);
    if (parent.parent != null) self.settle(parent);
}

/// Gives `event` to the model of `agent`. Takes ownership of it.
fn wakeAgent(self: *Loop, agent: *Agent, event: provider.Event) void {
    if (agent.parent == null) return self.wake(event);
    agent.events.append(self.core.gpa, event) catch {
        event.deinit(self.core.gpa);
        self.sendNotice(.err, "out of memory; the reply of a subagent was lost");
    };
    self.settle(agent);
}

/// The event that tells the parent of `agent` that it ended, with its last reply.
fn replyEvent(gpa: Allocator, agent: *const Agent) Allocator.Error!provider.Event {
    const session = agent.session.?;
    var reply: []const u8 = "";
    var index = session.history.items.len;
    while (index > 0) {
        index -= 1;
        switch (session.history.items[index]) {
            .assistant => |said| if (std.mem.trim(u8, said.text, &std.ascii.whitespace).len > 0) {
                reply = std.mem.trim(u8, said.text, &std.ascii.whitespace);
                break;
            },
            else => {},
        }
    }
    const ending: []const u8 = if (agent.out_of_memory)
        "the subagent ran out of memory"
    else if (session.abort.isSet())
        "the subagent was stopped"
    else
        session.problem.items;
    const id = session.id.?;
    const said = if (reply.len > 0)
        try gpa.print("agent {s} ended with this reply:\n\n{s}", .{ id, reply })
    else
        try gpa.print("agent {s} ended with no reply", .{id});
    defer gpa.free(said);
    const text = if (ending.len > 0) try gpa.print("{s}\n\n[{s}]", .{ said, ending }) else try gpa.dupe(u8, said);
    errdefer gpa.free(text);
    return .{ .source = try gpa.dupe(u8, "agent"), .text = text };
}

const Step = union(enum) {
    next: Run.Event,
    ended,
};

/// Advances `agent` through `initial` (or `begin` when null). Returns false
/// if the run ended (and `agent` was freed for a subagent).
fn advance(self: *Loop, agent: *Agent, initial: ?Run.Event) bool {
    var buffer: [Run.max_commands]Run.Command = undefined;
    var out: Run.Commands = .initBuffer(&buffer);
    if (initial) |event| agent.run.?.handle(event, &out) else agent.run.?.begin(&out);
    while (self.execute(agent, out.items)) |step| {
        switch (step) {
            .next => |event| {
                out.clearRetainingCapacity();
                agent.run.?.handle(event, &out);
            },
            .ended => return false,
        }
    }
    return true;
}

fn execute(self: *Loop, agent: *Agent, commands: []const Run.Command) ?Step {
    for (commands) |command| switch (command) {
        .compact, .wait_tools, .prepare, .stream, .wait_retry => {
            if (self.runCommand(agent, command)) |event| return .{ .next = event };
            return null;
        },
        .check => |index| {
            if (self.startCalls(agent, index)) |event| return .{ .next = event };
            return null;
        },
        .call => {
            if (self.continueCalls(agent, .run)) |event| return .{ .next = event };
            return null;
        },
        .change => {
            if (self.continueCalls(agent, .change)) |event| return .{ .next = event };
            return null;
        },
        .add_prompts => {
            // After an interrupt, queued prompts return to the user instead of steering.
            if (agent == self.agents.root() and !self.core.root.abort.isSet()) {
                agent.session.?.addPrompts(self.takeQueued().items()) catch return .{ .next = .out_of_memory };
            }
        },
        .add_events => self.addEvents(agent) catch return .{ .next = .out_of_memory },
        .end => |outcome| {
            self.endRun(agent, outcome);
            return .ended;
        },
        else => if (agent.session.?.execute(command) catch return .{ .next = .out_of_memory }) |event| {
            return .{ .next = event };
        },
    };
    return null;
}

fn runCommand(self: *Loop, agent: *Agent, command: Run.Command) ?Run.Event {
    const io = self.core.io;
    const session = handOff(agent);
    self.workers.start(io, worker, .{ agent, session, command }) catch {
        self.restore(.{ .agent = agent, .session = session });
        session.notify(.err, "no task is free to run the request");
        return .out_of_memory;
    };
    return null;
}

/// Moves `agent`'s session to a worker. The loop cannot reach it until
/// `restore` puts it back.
fn handOff(agent: *Agent) *Session {
    const session = agent.session.?;
    agent.session = null;
    // The worker sends through the core's sink. The loop's sink is for the loop's task.
    session.out = null;
    return session;
}

fn restore(self: *Loop, returned: Returned) void {
    assert(returned.agent.session == null);
    returned.session.out = self.ownSink();
    returned.agent.session = returned.session;
}

fn worker(agent: *Agent, session: *Session, command: Run.Command) void {
    const core = session.core;
    const event: Run.Event = if (session.execute(command)) |answered|
        answered.?
    else |err| switch (err) {
        error.OutOfMemory => .out_of_memory,
    };
    const answered: Answer = .{ .returned = .{ .agent = agent, .session = session }, .event = event };
    core.events.putUncancelable(core.io, .{ .run = answered }) catch unreachable;
}

fn workBatch(agent: *Agent, session: *Session) void {
    const core = session.core;
    session.runStep(&session.batch.?);
    const returned: Returned = .{ .agent = agent, .session = session };
    core.events.putUncancelable(core.io, .{ .batch = returned }) catch unreachable;
}

fn workStart(core: *Core, agent: *Agent, run: tools.Context.Metadata) void {
    core.registry.runStart(run, core.notifier());
    core.events.putUncancelable(core.io, .{ .started = agent }) catch unreachable;
}

fn workBeforeEnd(core: *Core, agent: *Agent, run: tools.Context.Metadata) void {
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    var returned: std.ArrayList([]const u8) = .empty;
    const arena = arena_state.allocator();
    core.registry.beforeRunEnd(arena, run, core.notifier(), &returned) catch returned.clearRetainingCapacity();
    var prompts: Core.Prompts = .{};
    for (returned.items) |prompt| {
        if (prompts.len == prompts.buffer.len) break;
        prompts.buffer[prompts.len] = core.gpa.dupe(u8, prompt) catch break;
        prompts.len += 1;
    }
    core.events.putUncancelable(core.io, .{ .ending = .{ .agent = agent, .prompts = prompts } }) catch unreachable;
}

fn workEnd(core: *Core, agent: *Agent, run: tools.Context.Metadata) void {
    core.registry.runEnd(run, core.notifier());
    core.events.putUncancelable(core.io, .{ .done = agent }) catch unreachable;
}

fn abortAll(self: *Loop) void {
    const core = self.core;
    core.status_lock.lockUncancelable(core.io);
    defer core.status_lock.unlock(core.io);
    for (core.sessions.items) |session| session.abort.set(core.io);
}

/// Gives each run an interrupt. While a worker holds a session, its run gets
/// the interrupt with the worker's answer. The abort makes the worker end early.
fn interruptRun(self: *Loop) void {
    self.interruptOne(self.agents.root());
    var index = self.agents.all().len;
    while (index > 1) {
        index -= 1;
        self.interruptOne(self.agents.all()[index]);
    }
}

fn interruptOne(self: *Loop, agent: *Agent) void {
    if (agent.run == null or agent.session == null) return;
    // The run starts once the run_start hooks finish, and sees the abort then.
    if (agent.in_hooks) return;
    _ = self.advance(agent, .interrupt);
}

fn startCalls(self: *Loop, agent: *Agent, index: u32) ?Run.Event {
    const session = agent.session.?;
    assert(session.batch == null);
    assert(index < session.run_context.?.stream.?.kept_calls.len);
    session.batch = Session.Batch.init(session, index) catch return .out_of_memory;
    return self.startStep(agent);
}

fn continueCalls(self: *Loop, agent: *Agent, step: Session.Batch.Step) ?Run.Event {
    const core = self.core;
    const session = agent.session.?;
    const batch = &session.batch.?;
    batch.step = step;
    if (step == .run and batch.busy()) {
        assert(!session.abort.isSet());
        if (session.isRoot()) {
            // An action that came after the last call ended is not for this one. Drop it
            // before tool_start publishes this call's actions, so no new action is dropped.
            var stale: [4]u8 = undefined;
            _ = core.actions.getUncancelable(core.io, &stale, 0) catch 0;
        }
        for (batch.calls, batch.results) |call, outcome| {
            if (outcome.state != .allowed) continue;
            // ziglint-ignore: Z026
            session.sendStart(batch.stream, call) catch {};
        }
    }
    return self.startStep(agent);
}

/// Hands the batch's current step to a worker. Answers at once when the
/// step has no work.
fn startStep(self: *Loop, agent: *Agent) ?Run.Event {
    const core = self.core;
    const session = agent.session.?;
    const batch = &session.batch.?;
    if (!batch.busy()) {
        if (batch.step == .change) batch.answer(Session.Batch.aborted);
        return stepEnded(agent);
    }
    _ = handOff(agent);
    self.workers.start(core.io, workBatch, .{ agent, session }) catch {
        self.restore(.{ .agent = agent, .session = session });
        batch.answer(switch (batch.step) {
            .check, .run => "not run: no task is free to run the call",
            .change => "the result is withheld: no task is free to run the hooks",
        });
        return stepEnded(agent);
    };
    return null;
}

fn stepEnded(agent: *Agent) Run.Event {
    const session = agent.session.?;
    var batch = session.batch.?;
    switch (batch.step) {
        .check => return .checked,
        .run => return .ran,
        .change => {},
    }
    session.batch = null;
    defer batch.deinit();
    session.recordBatch(&batch) catch return .out_of_memory;
    return .{ .called = @intCast(batch.calls.len) };
}

fn workerAnswered(self: *Loop, agent: *Agent, event: Run.Event) void {
    // The reply goes to the session file in this step, or is dropped.
    if (agent == self.agents.root() and event == .streamed) self.streaming.clear(self.core.gpa);
    if (agent.run == null) return self.compacted(event);
    if (agent.session.?.abort.isSet() and !agent.run.?.interrupted and event != .out_of_memory) {
        if (!self.advance(agent, .interrupt)) return;
    }
    var next = event;
    if (next == .streamed and next.streamed == .finished) {
        next.streamed.finished.events_pending = self.eventsFor(agent).items.len > 0;
    }
    _ = self.advance(agent, next);
}

/// Ends a manual compaction.
fn compacted(self: *Loop, event: Run.Event) void {
    const root = self.agents.root();
    if (event == .out_of_memory) return self.endRun(root, .out_of_memory);
    _ = root.session.?.execute(.record_summary) catch return self.endRun(root, .out_of_memory);
    if (self.core.root.abort.isSet()) self.sendNotice(.interrupted, "interrupted");
    self.endRun(root, .done);
}

fn checkModelAgain(self: *Loop) void {
    self.checkModel(self.agents.root());
    var index = self.agents.all().len;
    while (index > 1) {
        index -= 1;
        self.checkModel(self.agents.all()[index]);
    }
}

fn checkModel(self: *Loop, agent: *Agent) void {
    const run = agent.run orelse return;
    if (run.state != .waiting_model) return;
    _ = self.advance(agent, .{ .model = agent.session.?.checkModel() });
}

fn endRun(self: *Loop, agent: *Agent, outcome: Run.Outcome) void {
    const core = self.core;
    agent.run = null;
    agent.session.?.release();
    agent.session.?.out = null;
    if (agent.parent != null) {
        if (outcome == .out_of_memory) agent.out_of_memory = true;
        return self.endChildRun(agent);
    }
    if (outcome == .out_of_memory) self.sendNotice(.err, "out of memory");
    self.streaming.clear(core.gpa);
    if (self.waited) |name| core.gpa.free(name);
    self.waited = null;
    if (self.continueRun()) return;
    if (self.askBeforeEnd(agent)) return;
    self.runEndHooks(agent);
}

/// Runs the `run_end` hooks on a worker, then ends the run of `agent`.
fn runEndHooks(self: *Loop, agent: *Agent) void {
    const core = self.core;
    if (agent.parent != null and !core.registry.hasRunEnd()) return self.settle(agent);
    const run = agent.session.?.metadata();
    if (self.workers.start(core.io, workEnd, .{ core, agent, run })) {
        agent.in_hooks = true;
    } else |_| if (agent.parent == null) self.finish() else self.settle(agent);
}

/// Runs the `before_run_end` hooks on a worker. False when they do not run:
/// after an interrupt, or once they continued the run too often in a row.
fn askBeforeEnd(self: *Loop, agent: *Agent) bool {
    const core = self.core;
    if (!core.registry.hasBeforeRunEnd()) return false;
    if (agent.parent == null) {
        if (core.root.abort.isSet() or self.stopping) return false;
    } else if (!self.mayRunAgain(agent)) return false;
    if (agent.continues >= max_continues) {
        var text: [128]u8 = undefined;
        const fmt = "before_run_end hooks continued the run{s}{s} {d} times in a row, so it ends";
        const of = if (agent.parent == null) "" else " of agent ";
        self.sendNotice(.info, std.mem.print(&text, fmt, .{ of, agent.id, max_continues }) catch unreachable);
        return false;
    }
    const run = agent.session.?.metadata();
    self.workers.start(core.io, workBeforeEnd, .{ core, agent, run }) catch return false;
    agent.in_hooks = true;
    return true;
}

/// Continues the run with the prompts of `before_run_end` hooks, or with
/// prompts and events that wait. Ends the run when there are none. Takes
/// ownership of `prompts`.
fn continueWith(self: *Loop, prompts: Core.Prompts) void {
    const gpa = self.core.gpa;
    if (prompts.len == 0 or self.core.root.abort.isSet() or self.stopping) {
        for (prompts.items()) |prompt| gpa.free(prompt);
        if (self.continueRun()) return;
        return self.runEndHooks(self.agents.root());
    }

    self.agents.root().continues += 1;
    for (prompts.items()) |prompt| {
        const shown = gpa.dupe(u8, prompt) catch continue;
        self.send(.{ .user_message = shown });
    }

    self.running = false;
    self.startRun(prompts, true);
}

fn ownSink(self: *Loop) ClientSink {
    return .{ .ctx = self, .sendFn = sendOwn };
}

fn sendOwn(ctx: *anyopaque, message: protocol.Message) bool {
    const self: *Loop = @ptrCast(@alignCast(ctx));
    self.observe(message);
    self.send(message);
    return true;
}

fn startCompact(self: *Loop, args_json: []const u8) bool {
    assert(!self.running);
    assert(self.agents.root().session.?.run_context == null);
    const core = self.core;
    const Args = struct { instructions: []const u8 = "" };
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const args: Args = if (args_json.len == 0) .{} else std.json.parseFromSliceLeaky(
        Args,
        arena_state.allocator(),
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch .{};
    const instructions = core.gpa.dupe(u8, args.instructions) catch return false;
    core.root.abort.reset();
    self.agents.root().session.?.run_context = .{
        .waited = null,
        .now = self.agents.root().session.?.chosen(),
        .prompt_arena = .init(core.gpa),
        .instructions = instructions,
    };
    self.showRun();
    self.running = true;
    self.publish();
    self.showActivity();
    if (self.runCommand(self.agents.root(), .{ .compact = .manual })) |event| self.compacted(event);
    return true;
}

fn submit(self: *Loop, reply: Reply, prompt: []const u8) void {
    if (self.stopping) {
        self.core.gpa.free(prompt);
        return self.fail(reply, .refused);
    }
    if (self.selection().isNone()) {
        self.core.gpa.free(prompt);
        return self.fail(reply, .no_model);
    }
    self.waiting_for_user = false;
    self.queued.appendBounded(prompt) catch {
        self.core.gpa.free(prompt);
        return self.fail(reply, .refused);
    };
    if (self.core.gpa.dupe(u8, prompt)) |copy| self.send(.{ .queued_prompt = copy }) else |_| {}
    if (self.running) self.publish();
    self.answer(reply, .submit);
    if (!self.running) {
        self.showRun();
        self.startRun(self.takeQueued(), false);
    }
}

/// Drains all queued prompts and sends `prompt_start` for each.
fn takeQueued(self: *Loop) Core.Prompts {
    var taken: Core.Prompts = .{ .len = self.queued.items.len };
    @memcpy(taken.buffer[0..taken.len], self.queued.items);
    self.queued.clearRetainingCapacity();
    if (taken.len > 0) self.agents.root().continues = 0;
    for (taken.items()) |prompt| self.send(.{ .prompt_start = self.core.gpa.dupe(u8, prompt) catch "" });
    self.publish();
    return taken;
}

/// Starts the next run at once when prompts or events wait, so the run goes
/// on without `run_end`. False after an interrupt.
fn continueRun(self: *Loop) bool {
    if (self.core.root.abort.isSet() or self.stopping) return false;
    const prompts: Core.Prompts = if (self.queued.items.len > 0)
        self.takeQueued()
    else if (self.pending_events.items.len > 0 and !self.waiting_for_user)
        .{}
    else
        return false;
    self.running = false;
    self.startRun(prompts, true);
    return true;
}

fn finish(self: *Loop) void {
    self.running = false;
    self.setActivityText(null);
    defer self.showActivity();
    defer self.publish();
    if (self.core.root.abort.isSet()) {
        self.returnQueued();
        self.waiting_for_user = true;
    }
    if (self.queued.items.len > 0) {
        return self.startRun(self.takeQueued(), false);
    }
    if (self.pending_events.items.len > 0 and !self.waiting_for_user and !self.stopping) {
        return self.startRun(.{}, false);
    }
    self.run_started_ms = null;
    self.sendStatus();
}

/// Ends the run and stops running action functions. The loop keeps running
/// until its workers are done, because they can still send to it.
fn stop(self: *Loop) void {
    const core = self.core;
    self.stopping = true;
    for (self.queued.items) |prompt| core.gpa.free(prompt);
    self.queued.clearRetainingCapacity();
    self.cancelDialogs();
    self.abortAll();
    if (core.caller) |caller| caller.stop(caller.ctx);
    self.interruptRun();
}

/// Sends the text of every queued prompt back and takes them off the queue.
fn returnQueued(self: *Loop) void {
    const gpa = self.core.gpa;
    const taken = self.queued.items;
    if (taken.len == 0) {
        return;
    }
    defer {
        for (taken) |prompt| gpa.free(prompt);
        self.queued.clearRetainingCapacity();
    }
    var parts: [Core.max_queued][]const u8 = undefined;
    var kept: usize = 0;
    for (taken) |prompt| {
        if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) {
            continue;
        }
        parts[kept] = prompt;
        kept += 1;
    }
    const text = std.mem.join(gpa, "\n\n", parts[0..kept]) catch text: {
        self.sendNotice(.err, "out of memory; the queued prompts were lost");
        break :text "";
    };
    self.send(.{ .prompts_returned = .{ .count = taken.len, .text = text } });
}

/// Sends the method result for `reply`.
fn answer(self: *Loop, reply: Reply, result: protocol.Response.Result) void {
    self.respond(reply, .{ .result = result });
}

fn fail(self: *Loop, reply: Reply, code: protocol.Response.Error.Code) void {
    self.respond(reply, .{ .err = .{ .code = code } });
}

fn failMessage(self: *Loop, reply: Reply, code: protocol.Response.Error.Code, message: []const u8) void {
    const text = self.core.gpa.dupe(u8, message) catch "";
    self.respond(reply, .{ .err = .{ .code = code, .message = text } });
}

fn sendSession(self: *Loop) void {
    const gpa = self.core.gpa;
    const id = gpa.dupe(u8, self.core.session_id) catch return;
    const cwd = gpa.dupe(u8, self.core.cwd) catch {
        gpa.free(id);
        return;
    };
    self.send(.{ .session = .{ .id = id, .cwd = cwd } });
}

fn listSessions(self: *Loop, reply: Reply, all: bool) void {
    if (self.ending) return self.fail(reply, .busy);
    const core = self.core;
    const root = core.sessions_root orelse return self.answer(reply, .{ .list_sessions = &.{} });
    const root_copy = core.gpa.dupe(u8, root) catch return self.fail(reply, .busy);
    const cwd_copy: ?[]u8 = if (all) null else core.gpa.dupe(u8, core.cwd) catch {
        core.gpa.free(root_copy);
        return self.fail(reply, .busy);
    };
    self.workers.start(core.io, listSessionsWorker, .{ core, reply, root_copy, cwd_copy }) catch {
        core.gpa.free(root_copy);
        if (cwd_copy) |path| core.gpa.free(path);
        return self.fail(reply, .busy);
    };
}

fn listSessionsWorker(core: *Core, reply: Reply, root: []u8, cwd: ?[]u8) void {
    defer core.gpa.free(root);
    defer if (cwd) |path| core.gpa.free(path);
    const list = journal.list(core.gpa, core.io, root, cwd) catch |err| {
        const msg = core.gpa.print("cannot list sessions: {t}", .{err}) catch core.gpa.dupe(u8, "") catch "";
        core.events.putUncancelable(core.io, .{ .sessions_listed = .{
            .reply = reply,
            .result = .{ .err = msg },
        } }) catch unreachable;
        return;
    };
    core.events.putUncancelable(core.io, .{ .sessions_listed = .{
        .reply = reply,
        .result = .{ .ok = list },
    } }) catch unreachable;
}

fn canSwitchSession(self: *Loop) bool {
    return !self.busy() and self.functions == 0 and self.deliveries == 0 and
        self.clients.pending.items.len == 0 and self.restarting == null;
}

const PreparedSession = struct {
    id: []const u8,
    cwd: []const u8,
    journal: *journal.Journal,
    dir: std.Io.Dir,
    own_dir: ?std.Io.Dir,
    spill: tools.Context.Spill,
    loaded: ?journal.Loaded = null,

    fn deinit(self: *PreparedSession, gpa: Allocator, io: std.Io) void {
        if (self.loaded) |loaded| loaded.deinit(gpa);
        gpa.free(self.spill.sub_path);
        gpa.free(self.spill.path);
        self.journal.close();
        gpa.destroy(self.journal);
        if (self.own_dir) |dir| dir.close(io);
        gpa.free(self.cwd);
        gpa.free(self.id);
        self.* = undefined;
    }
};

fn prepareNewSession(self: *Loop, err_buf: *[192]u8, err_msg: *[]const u8) !PreparedSession {
    const core = self.core;
    const gpa = core.gpa;
    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(core.io);
    const dir: std.Io.Dir = if (core.sessions_root) |root| blk: {
        const opened = journal.openDir(core.io, root, core.cwd) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot open sessions directory: {t}",
                .{err},
            ) catch "cannot open sessions directory";
            return err;
        };
        own_dir = opened;
        break :blk opened;
    } else core.session_dir.?;

    const id_buf = journal.newId(core.io);
    const new_id = try gpa.dupe(u8, &id_buf);
    errdefer gpa.free(new_id);
    const new_cwd = try gpa.dupe(u8, core.cwd);
    errdefer gpa.free(new_cwd);

    const new_journal = try gpa.create(journal.Journal);
    errdefer gpa.destroy(new_journal);
    new_journal.create(core.io, dir, new_id, new_cwd) catch |err| {
        err_msg.* = std.mem.print(
            err_buf,
            "cannot start a session file: {t}",
            .{err},
        ) catch "cannot start a session file";
        return err;
    };
    errdefer new_journal.close();

    const new_spill = try spillFor(gpa, core.io, dir, new_id);
    return .{
        .id = new_id,
        .cwd = new_cwd,
        .journal = new_journal,
        .dir = dir,
        .own_dir = own_dir,
        .spill = new_spill,
    };
}

fn prepareSwitchSession(
    self: *Loop,
    id: []const u8,
    target_cwd: []const u8,
    err_buf: *[192]u8,
    err_msg: *[]const u8,
) !PreparedSession {
    const core = self.core;
    const gpa = core.gpa;

    const new_cwd: []const u8 = if (target_cwd.len > 0 and !std.mem.eql(u8, target_cwd, core.cwd)) blk: {
        const opened = std.Io.Dir.cwd().openDir(core.io, target_cwd, .{}) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot open directory {s}: {t}",
                .{ target_cwd, err },
            ) catch "cannot open session directory";
            return err;
        };
        defer opened.close(core.io);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = real_buf[0 .. opened.realPath(core.io, &real_buf) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot resolve directory {s}: {t}",
                .{ target_cwd, err },
            ) catch "cannot resolve session directory";
            return err;
        }];
        break :blk try gpa.dupe(u8, real);
    } else try gpa.dupe(u8, core.cwd);
    errdefer gpa.free(new_cwd);

    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(core.io);
    const dir: std.Io.Dir = if (core.sessions_root) |root| blk: {
        const opened = journal.openDirExisting(core.io, root, new_cwd) catch |err| {
            err_msg.* = switch (err) {
                error.FileNotFound, error.NotDir => "session not found",
                else => std.mem.print(
                    err_buf,
                    "cannot open sessions directory: {t}",
                    .{err},
                ) catch "cannot open sessions directory",
            };
            return err;
        };
        own_dir = opened;
        break :blk opened;
    } else if (target_cwd.len == 0 and core.session_dir != null)
        core.session_dir.?
    else {
        err_msg.* = "sessions are not available";
        return error.FileNotFound;
    };

    const new_id = try gpa.dupe(u8, id);
    errdefer gpa.free(new_id);

    const new_journal = try gpa.create(journal.Journal);
    errdefer gpa.destroy(new_journal);
    var damage: journal.Damage = .{};
    const loaded = new_journal.open(gpa, core.io, dir, id, &damage) catch |err| {
        err_msg.* = switch (err) {
            error.WouldBlock => "session is already in use",
            error.FileNotFound, error.InvalidSessionId => "session not found",
            error.Invalid => std.mem.print(
                err_buf,
                "session file is not valid (line {d})",
                .{damage.line},
            ) catch "session file is not valid",
            error.UnsupportedVersion => "session file is from a newer jig",
            else => std.mem.print(err_buf, "cannot open session: {t}", .{err}) catch "cannot open session",
        };
        return err;
    };
    errdefer new_journal.close();
    errdefer loaded.deinit(gpa);

    const new_spill = try spillFor(gpa, core.io, dir, new_id);
    return .{
        .id = new_id,
        .cwd = new_cwd,
        .journal = new_journal,
        .dir = dir,
        .own_dir = own_dir,
        .spill = new_spill,
        .loaded = loaded,
    };
}

fn newSession(self: *Loop, reply: Reply) void {
    const core = self.core;
    if (!self.canSwitchSession()) return self.fail(reply, .busy);

    const keeps_file = if (core.root.session_file) |session_file| session_file.memory == null else false;
    if (!keeps_file and core.session_dir == null) {
        var random_bytes: [16]u8 = undefined;
        core.io.random(&random_bytes);
        core.affinity = std.fmt.bytesToHex(random_bytes, .lower);
        const changed: Core.SessionChange.Changed = if (core.on_session) |hook|
            hook.changed(hook.ctx, "", core.cwd, null) catch .{}
        else
            .{};
        if (core.root.session_file) |session_file| session_file.clear();
        self.resetSession(&.{}, core.root.session_file, 0, .{}, null);
        self.finishSessionSwitch(null, null, changed);
        return self.answer(reply, .new_session);
    }

    var err_buf: [192]u8 = undefined;
    var err_msg: []const u8 = "out of memory";
    var prepared = self.prepareNewSession(&err_buf, &err_msg) catch {
        return self.failMessage(reply, .session_failed, err_msg);
    };
    var changed: Core.SessionChange.Changed = .{};
    if (core.on_session) |hook| {
        changed = hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
            prepared.deinit(core.gpa, core.io);
            const msg = std.mem.print(
                &err_buf,
                "cannot update session environment: {t}",
                .{err},
            ) catch "cannot update session environment";
            return self.failMessage(reply, .session_failed, msg);
        };
    }
    self.commitSession(prepared, &.{}, 0, .{}, null);
    self.finishSessionSwitch(null, null, changed);
    self.answer(reply, .new_session);
}

fn switchSession(self: *Loop, reply: Reply, id: []const u8, target_cwd: []const u8) void {
    const core = self.core;
    const gpa = core.gpa;
    defer gpa.free(id);
    defer gpa.free(target_cwd);
    if (!self.canSwitchSession()) return self.fail(reply, .busy);
    if (id.len > 0 and std.mem.eql(u8, id, core.session_id)) {
        return self.answer(reply, .switch_session);
    }

    var err_buf: [192]u8 = undefined;
    var err_msg: []const u8 = "out of memory";
    var prepared = self.prepareSwitchSession(id, target_cwd, &err_buf, &err_msg) catch {
        return self.failMessage(reply, .session_failed, err_msg);
    };
    var changed: Core.SessionChange.Changed = .{};
    if (core.on_session) |hook| {
        changed = hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
            prepared.deinit(gpa, core.io);
            const msg = std.mem.print(
                &err_buf,
                "cannot switch to directory {s}: {t}",
                .{ prepared.cwd, err },
            ) catch "cannot switch directory";
            return self.failMessage(reply, .session_failed, msg);
        };
    }
    const loaded = prepared.loaded.?;

    // Ownership of `loaded.history` and `loaded.used` transfers to the core.
    gpa.free(loaded.id);
    const context_tokens: u64 = if (loaded.last_request) |last| last.usage.total() else 0;
    self.commitSession(prepared, loaded.history, context_tokens, loaded.used, loaded.last_request);
    if (loaded.last_request) |last| gpa.free(last.model);

    var unknown: ?[]const u8 = null;
    defer if (unknown) |text| gpa.free(text);
    var new_selection: ?Core.Selection = null;
    const now = self.selection();
    const wanted: ?struct { model: []const u8, level: models.Level } = if (loaded.selection) |saved|
        .{ .model = saved.model, .level = saved.level }
    else if (changed.model != null or (changed.level != null and !now.isNone()))
        .{
            .model = changed.model orelse core.full_names[now.model],
            .level = changed.level orelse now.wanted,
        }
    else
        null;
    defer if (loaded.selection) |saved| gpa.free(saved.model);
    if (wanted) |saved| {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        const usable_index: ?usize = if (models.indexOf(core.models, saved.model)) |index|
            if (core.usable(&core.models[index])) index else null
        else
            null;
        if (usable_index) |index| {
            const picked: Core.Selection = .{
                .model = @intCast(index),
                .level = models.clamp(&core.models[index], saved.level),
                .wanted = saved.level,
            };
            core.root.selection = picked;
            new_selection = picked;
        } else {
            const of = if (loaded.selection != null) "the session" else "the default agent";
            unknown = gpa.print("the model {s} of {s} is not known", .{ saved.model, of }) catch null;
        }
    }

    self.finishSessionSwitch(new_selection, unknown, changed);
    self.answer(reply, .switch_session);
}

fn commitSession(
    self: *Loop,
    prepared: PreparedSession,
    history: []provider.Message,
    context_tokens: u64,
    used: models.Used,
    last_request: ?journal.Request,
) void {
    const core = self.core;
    const gpa = core.gpa;
    core.releaseOwnSession();
    core.own_session_dir = prepared.own_dir;
    core.session_dir = prepared.dir;
    core.own_spill = prepared.spill;
    core.spill = prepared.spill;
    {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        gpa.free(core.session_id);
        core.session_id = prepared.id;
    }
    gpa.free(core.cwd);
    core.cwd = prepared.cwd;
    core.next_agent.store(1, .monotonic);
    self.resetSession(history, prepared.journal, context_tokens, used, last_request);
}

fn resetSession(
    self: *Loop,
    history: []provider.Message,
    session_file: ?*journal.Journal,
    context_tokens: u64,
    used: models.Used,
    last_request: ?journal.Request,
) void {
    const core = self.core;
    const gpa = core.gpa;
    const root = self.agents.root().session.?;
    for (root.history.items) |message| message.deinit(gpa);
    root.history.deinit(gpa);
    root.history = .fromOwnedSlice(history);
    root.useFile(session_file);
    root.journaled = null;
    root.context_tokens = context_tokens;
    root.seen.deinit();
    root.seen = .init(gpa, core.cwd);
    root.problem.clearRetainingCapacity();
    core.resetUsage(used, last_request);

    for (self.pending_events.items) |event| event.deinit(gpa);
    self.pending_events.clearRetainingCapacity();
    self.waiting_for_user = false;
    self.clients.dropKept(gpa);
    self.cancelDialogs();
}

fn finishSessionSwitch(
    self: *Loop,
    selection_changed: ?Core.Selection,
    unknown: ?[]const u8,
    changed: Core.SessionChange.Changed,
) void {
    self.problems.replace(self.core.gpa, changed.read, changed.problems) catch self.sendNotice(.err, "out of memory");
    self.sendSession();
    if (self.clients.uis.items.len > 0) {
        for (changed.problems) |problem| self.sendNotice(problem.kind, problem.text);
    }
    if (selection_changed) |picked| self.announce(self.core.session_id, picked);
    self.clients.endAllSubscriptions(self.core.gpa);
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
    if (unknown) |text| self.sendNotice(.err, text);
    self.publish();
}

fn spillFor(gpa: Allocator, io: std.Io, dir: std.Io.Dir, id: []const u8) !tools.Context.Spill {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sub_path = try std.Io.Dir.path.join(gpa, &.{ id, "output" });
    errdefer gpa.free(sub_path);
    const path = try std.Io.Dir.path.join(gpa, &.{ buffer[0..try dir.realPath(io, &buffer)], sub_path });
    return .{ .dir = dir, .sub_path = sub_path, .path = path };
}

fn send(self: *Loop, message: protocol.Message) void {
    self.clients.send(self.core.gpa, message);
}

fn respond(self: *Loop, reply: Reply, outcome: protocol.Response.Outcome) void {
    self.clients.respond(self.core.gpa, reply, outcome);
}

/// Replays the transcript to `peer` only.
fn replayTo(self: *Loop, peer: Peer) void {
    const before = self.clients.focus(peer);
    defer self.clients.unfocus(before);
    self.replay();
}

fn sendNotice(self: *Loop, kind: Notice.Kind, text: []const u8) void {
    const copy = self.core.gpa.dupe(u8, text) catch return;
    self.send(.{ .notice = .{ .kind = kind, .text = copy } });
}

const testing = std.testing;

test "the root takes no heap memory" {
    var root_agent: Agent = .{ .session = null };
    var agents: Agents = undefined;
    agents.init(testing.failing_allocator, &root_agent);
    defer agents.deinit();
    try testing.expectEqual(&root_agent, agents.root());
}

test "the root stays first when subagents are removed" {
    var nodes: [20]Agent = @splat(.{ .session = null });
    var agents: Agents = undefined;
    agents.init(testing.allocator, &nodes[0]);
    defer agents.deinit();
    for (nodes[1..]) |*node| try agents.add(node);
    try testing.expectEqual(nodes.len, agents.all().len);

    agents.remove(&nodes[1]);
    agents.remove(&nodes[19]);
    agents.remove(&nodes[7]);
    try testing.expectEqual(nodes.len - 3, agents.all().len);
    try testing.expectEqual(&nodes[0], agents.root());
}

test "a full inline list reports running out of memory" {
    var nodes: [9]Agent = @splat(.{ .session = null });
    var agents: Agents = undefined;
    agents.init(testing.failing_allocator, &nodes[0]);
    defer agents.deinit();
    for (nodes[1..8]) |*node| try agents.add(node);
    try testing.expectError(error.OutOfMemory, agents.add(&nodes[8]));
    try testing.expectEqual(8, agents.all().len);
}

fn work(done: *std.Io.Event) void {
    done.set(testing.io);
}

test "a worker counts as working until it tells that it ended" {
    var workers: Workers = .{};
    var done: std.Io.Event = .unset;
    try workers.start(testing.io, work, .{&done});
    try testing.expect(!workers.idle());
    try done.wait(testing.io);
    try testing.expect(!workers.idle());
    workers.ended();
    try testing.expect(workers.idle());
    workers.await(testing.io);
}

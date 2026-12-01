//! The state of the loop task. No other task can reach it.

const std = @import("std");

const provider = @import("../provider.zig");
const trace = @import("../trace.zig");
const models = @import("../models.zig");
const protocol = @import("../protocol.zig");
const content = @import("../ui/content.zig");
const actions = @import("../ui/actions.zig");
const dialogs = @import("../ui/dialog.zig");
const Journal = @import("../Journal.zig");
const session_dirs = @import("../session_dirs.zig");
const tools = @import("../tools.zig");
const Latch = @import("../Latch.zig");
const DirectoryChange = @import("../registry.zig").DirectoryChange;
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
const Place = @import("Place.zig");
const Agent = @import("Agent.zig");
const Run = @import("Run.zig");

const Loop = @This();

core: *Core,
clients: Clients = .{},
problems: Problems,
/// The connection that gets the response to a restart. The restart runs
/// once that response went to its UI.
restarting: ?u32 = null,
/// Every agent of the tree, the root first.
agents: Agents = undefined,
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
/// The activity that the last status reported.
reported: ?Reported = null,
catalog: Core.CatalogState = .idle,

/// How many times in a row `before_run_end` hooks can continue a run.
pub const max_continues = Agent.max_continues;

pub const Reply = struct { id: protocol.RequestId, to: Peer };

/// The connections and the UIs and subscribers among them.
const Clients = struct {
    /// The attached UIs, in the order they attached.
    uis: std.ArrayList(Ui) = .empty,
    /// At most one for each client.
    subscriptions: std.ArrayList(Subscription) = .empty,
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

    const Ui = struct {
        peer: Peer,
        /// MIME types accepted by this UI in tool bodies (`text/plain` is always included). Owned.
        accept: []const []const u8 = &.{},

        fn deinit(self: Ui, gpa: Allocator) void {
            freeAccept(gpa, self.accept);
        }
    };

    /// A client that gets an agent's transcript.
    const Subscription = struct {
        peer: Peer,
        /// Owned.
        agent: []const u8,
    };

    /// The clients that a message goes to.
    const Audience = union(enum) {
        /// The subscribers of an agent, and the root's subscribers too when
        /// `root` is set.
        transcript: struct { agent: []const u8, root: ?[]const u8 = null },
        /// The UIs and the subscribers.
        tree,
        uis,
    };

    /// An attach that waits on `ui_attach` hooks. Its UI gets nothing else
    /// from the session until the response.
    const PendingAttach = struct {
        id: protocol.RequestId,
        peer: Peer,
        seq: u32,
        /// Owned until moved into `Ui` or freed on cancel/drop.
        accept: []const []const u8 = &.{},

        fn deinit(self: PendingAttach, gpa: Allocator) void {
            freeAccept(gpa, self.accept);
        }
    };

    fn freeAccept(gpa: Allocator, list: []const []const u8) void {
        for (list) |mime| gpa.free(mime);
        gpa.free(list);
    }

    fn deinit(self: *Clients, gpa: Allocator) void {
        for (self.unseen.items) |notice| gpa.free(notice.text);
        self.unseen.deinit(gpa);
        if (self.returned) |text| gpa.free(text);
        for (self.subscriptions.items) |subscription| gpa.free(subscription.agent);
        self.subscriptions.deinit(gpa);
        for (self.uis.items) |ui| ui.deinit(gpa);
        self.uis.deinit(gpa);
        for (self.pending.items) |pending| pending.deinit(gpa);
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
        self.removeUi(gpa, serial);
        if (self.pendingIndex(serial)) |index| self.pending.orderedRemove(index).deinit(gpa);
        self.unsubscribe(gpa, serial);
    }

    /// Fails each attach that waits and detaches each UI.
    fn close(self: *Clients, gpa: Allocator) void {
        while (self.pending.items.len > 0) self.dropAttach(gpa, 0);
        for (self.uis.items) |ui| ui.deinit(gpa);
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

    /// Makes `peer` a subscriber of the agent `id` in place of its
    /// earlier subscription. Takes ownership of `id`.
    fn subscribe(self: *Clients, gpa: Allocator, peer: Peer, id: []const u8) Allocator.Error!void {
        errdefer gpa.free(id);
        self.unsubscribe(gpa, peer.serial);
        try self.subscriptions.append(gpa, .{ .peer = peer, .agent = id });
    }

    /// Tells each subscriber of the agent `id`, or of any agent when `id`
    /// is null, that its subscription ended, then drops those subscriptions.
    fn endSubscriptions(self: *Clients, id: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.subscriptions.items.len) {
            const subscription = self.subscriptions.items[index];
            if (id) |agent| if (!std.mem.eql(u8, agent, subscription.agent)) {
                index += 1;
                continue;
            };
            _ = self.subscriptions.orderedRemove(index);
            subscription.peer.send(.{ .subscription_end = subscription.agent }, .limited);
        }
    }

    /// Adds an attach that waits on its hooks. Returns its sequence number.
    fn queueAttach(
        self: *Clients,
        gpa: Allocator,
        id: protocol.RequestId,
        peer: Peer,
        accept: []const []const u8,
    ) Allocator.Error!u32 {
        const seq = self.attach_seq +% 1;
        try self.pending.append(gpa, .{ .id = id, .peer = peer, .seq = seq, .accept = accept });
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
    fn dropAttach(self: *Clients, gpa: Allocator, index: usize) void {
        const pending = self.pending.orderedRemove(index);
        pending.deinit(gpa);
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

    fn uiIndex(self: *const Clients, serial: u32) ?usize {
        for (self.uis.items, 0..) |ui, index| if (ui.peer.serial == serial) return index;
        return null;
    }

    fn acceptOf(self: *const Clients, serial: u32) []const []const u8 {
        const index = self.uiIndex(serial) orelse return &.{};
        return self.uis.items[index].accept;
    }

    fn pendingIndex(self: *const Clients, serial: u32) ?usize {
        for (self.pending.items, 0..) |pending, index| if (pending.peer.serial == serial) return index;
        return null;
    }

    fn subscriberIndex(self: *const Clients, serial: u32) ?usize {
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (subscription.peer.serial == serial) return index;
        }
        return null;
    }

    fn removeUi(self: *Clients, gpa: Allocator, serial: u32) void {
        if (self.uiIndex(serial)) |index| self.uis.orderedRemove(index).deinit(gpa);
    }

    fn unsubscribe(self: *Clients, gpa: Allocator, serial: u32) void {
        const index = self.subscriberIndex(serial) orelse return;
        gpa.free(self.subscriptions.orderedRemove(index).agent);
    }

    /// Sends a response to the client that asked, unless its connection closed.
    fn respond(self: *Clients, gpa: Allocator, reply: Reply, outcome: protocol.Response.Outcome) void {
        const message: protocol.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
        if (std.mem.findScalar(u32, self.connections.items, reply.to.serial) == null) {
            return message.deinit(gpa);
        }
        reply.to.send(message, self.budget);
    }

    /// Sends a message of the agent `agent`. Its transcript goes to its
    /// subscribers, the tree's state to the UIs and the subscribers, and
    /// other messages to the UIs. Without a UI, keeps recent notices and
    /// returned prompts for the next UI and drops other messages.
    fn send(self: *Clients, gpa: Allocator, agent: []const u8, root: ?[]const u8, message: protocol.Message) void {
        if (self.only) |peer| {
            const filtered = self.filterForPeer(gpa, peer, message);
            return peer.send(filtered, self.budget);
        }
        const audience: Audience = if (forAgent(message))
            .{ .transcript = .{ .agent = agent, .root = root } }
        else if (forTree(message)) .tree else .uis;
        if (self.sendAll(gpa, audience, message)) return;
        switch (message) {
            .notice => |notice| self.keepUnseen(gpa, notice),
            .prompts_returned => |returned| self.keepReturned(gpa, returned.text),
            else => message.deinit(gpa),
        }
    }

    /// Sends `message` to each client of `audience` once. Returns false,
    /// and keeps `message`, when there is none.
    fn sendAll(self: *Clients, gpa: Allocator, audience: Audience, message: protocol.Message) bool {
        if (message == .tool_call or message == .tool_result) {
            return self.sendFiltered(gpa, audience, message);
        }
        var last: ?Peer = null;
        if (audience != .transcript) for (self.uis.items) |ui| {
            self.sendBefore(gpa, &last, ui.peer, message);
        };
        if (audience != .uis) for (self.subscriptions.items) |subscription| {
            const wanted = switch (audience) {
                .transcript => |route| std.mem.eql(u8, subscription.agent, route.agent) or
                    if (route.root) |root| std.mem.eql(u8, subscription.agent, root) else false,
                .tree => self.uiIndex(subscription.peer.serial) == null,
                .uis => unreachable,
            };
            if (wanted) self.sendBefore(gpa, &last, subscription.peer, message);
        };
        const peer = last orelse return false;
        peer.send(message, self.budget);
        return true;
    }

    /// Sends a per-connection accept-filtered copy of a `tool_call` or `tool_result`
    /// to every matching subscriber and frees `message` once sent.
    fn sendFiltered(self: *Clients, gpa: Allocator, audience: Audience, message: protocol.Message) bool {
        var sent = false;
        for (self.subscriptions.items) |subscription| {
            const route = audience.transcript;
            const wanted = std.mem.eql(u8, subscription.agent, route.agent) or
                if (route.root) |root| std.mem.eql(u8, subscription.agent, root) else false;
            if (!wanted) continue;
            sent = true;
            const copy = self.cloneFiltered(gpa, subscription.peer, message) catch continue;
            subscription.peer.send(copy, self.budget);
        }
        if (sent) message.deinit(gpa);
        return sent;
    }

    /// Filters a `tool_call` or `tool_result` body in place for one peer.
    fn filterForPeer(self: *const Clients, gpa: Allocator, peer: Peer, message: protocol.Message) protocol.Message {
        var out = message;
        const accept = self.acceptOf(peer.serial);
        switch (out) {
            .tool_call => |*call| {
                const filtered = tools.content.filterBody(gpa, call.body, accept) catch return out;
                tools.content.deinitBody(gpa, call.body);
                call.body = filtered;
            },
            .tool_result => |*result| {
                const filtered = tools.content.filterBody(gpa, result.body, accept) catch return out;
                tools.content.deinitBody(gpa, result.body);
                result.body = filtered;
            },
            else => {},
        }
        return out;
    }

    /// Clones `message` with its body filtered for `peer`'s accept list.
    fn cloneFiltered(
        self: *const Clients,
        gpa: Allocator,
        peer: Peer,
        message: protocol.Message,
    ) Allocator.Error!protocol.Message {
        const accept = self.acceptOf(peer.serial);
        switch (message) {
            .tool_call => |call| {
                const id = try gpa.dupe(u8, call.id);
                errdefer gpa.free(id);
                const parent = if (call.parent) |p| try gpa.dupe(u8, p) else null;
                errdefer if (parent) |p| gpa.free(p);
                const name = try gpa.dupe(u8, call.name);
                errdefer gpa.free(name);
                const summary = try call.summary.dupe(gpa);
                errdefer summary.deinit(gpa);
                return .{ .tool_call = .{
                    .id = id,
                    .parent = parent,
                    .name = name,
                    .summary = summary,
                    .body = try tools.content.filterBody(gpa, call.body, accept),
                } };
            },
            .tool_result => |result| {
                const call_id = try gpa.dupe(u8, result.call_id);
                errdefer gpa.free(call_id);
                const summary = try result.summary.dupe(gpa);
                errdefer summary.deinit(gpa);
                return .{ .tool_result = .{
                    .call_id = call_id,
                    .is_error = result.is_error,
                    .summary = summary,
                    .body = try tools.content.filterBody(gpa, result.body, accept),
                    .time = result.time,
                } };
            },
            else => return wire.own(protocol.Message, gpa, message),
        }
    }

    /// Sends a copy of `message` to `last.*` and makes `peer` the last client.
    fn sendBefore(self: *Clients, gpa: Allocator, last: *?Peer, peer: Peer, message: protocol.Message) void {
        if (last.*) |before| before.send(wire.own(protocol.Message, gpa, message) catch return, self.budget);
        last.* = peer;
    }

    /// Whether `message` is part of the tree's state, which the UIs and
    /// the subscribers get.
    fn forTree(message: protocol.Message) bool {
        return switch (message) {
            .status,
            .usage,
            .queued_prompt,
            .prompt_start,
            .selection,
            .agent_start,
            .agent_end,
            .session,
            => true,
            else => false,
        };
    }

    /// Whether `message` belongs to an agent's transcript, which only its
    /// subscribers get.
    fn forAgent(message: protocol.Message) bool {
        return switch (message) {
            .replay_start,
            .replay_end,
            .user_message,
            .reply_start,
            .text_delta,
            .thinking_delta,
            .stream_discard,
            .tool_call,
            .tool_start,
            .tool_output,
            .tool_result,
            .event,
            .compaction,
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
    /// The calls that have not started, and their agents.
    pending: std.ArrayList(Pending) = .empty,

    const Pending = struct { id: []const u8, agent: *const Node };

    const Running = struct {
        id: []const u8,
        started_ms: i64,
        /// Named `tool.action`.
        actions: []const actions.Available,
        /// The agent that makes the call.
        agent: *const Node,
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
        self.pending.deinit(gpa);
        self.* = undefined;
    }

    fn clear(self: *Calls, gpa: Allocator) void {
        for (self.running.items) |*call| call.deinit(gpa);
        self.running.clearRetainingCapacity();
        for (self.pending.items) |pending| gpa.free(pending.id);
        self.pending.clearRetainingCapacity();
    }

    /// Drops the calls of `agent`, once its run ended.
    fn endRun(self: *Calls, gpa: Allocator, agent: *const Node) void {
        var at: usize = 0;
        while (at < self.running.items.len) {
            if (self.running.items[at].agent != agent) {
                at += 1;
                continue;
            }
            var call = self.running.orderedRemove(at);
            call.deinit(gpa);
        }
        at = 0;
        while (at < self.pending.items.len) {
            if (self.pending.items[at].agent != agent) {
                at += 1;
                continue;
            }
            gpa.free(self.pending.swapRemove(at).id);
        }
    }

    /// The newest call of `agent`.
    fn newest(self: *const Calls, agent: *const Node) ?Running {
        var at = self.running.items.len;
        while (at > 0) {
            at -= 1;
            if (self.running.items[at].agent == agent) return self.running.items[at];
        }
        return null;
    }

    /// Adds the call `id` of `agent` to the calls that have not started.
    fn addPending(self: *Calls, gpa: Allocator, id: []const u8, agent: *const Node) void {
        const copy = gpa.dupe(u8, id) catch return;
        self.pending.append(gpa, .{ .id = copy, .agent = agent }) catch gpa.free(copy);
    }

    /// Records the start of a call. A call that is not pending is the call of `fallback`.
    fn start(
        self: *Calls,
        gpa: Allocator,
        started: @FieldType(protocol.Message, "tool_start"),
        fallback: *const Node,
    ) Allocator.Error!void {
        const id = try gpa.dupe(u8, started.call_id);
        errdefer gpa.free(id);
        const list = try actions.copyList(gpa, started.actions);
        errdefer actions.freeList(gpa, list);
        const agent = for (self.pending.items, 0..) |pending, at| {
            if (!std.mem.eql(u8, pending.id, id)) continue;
            const found = self.pending.swapRemove(at);
            gpa.free(found.id);
            break found.agent;
        } else fallback;
        try self.running.append(
            gpa,
            .{ .id = id, .started_ms = started.started_ms, .actions = list, .agent = agent },
        );
    }

    fn show(self: *Calls, gpa: Allocator, id: []const u8, text: []const u8) void {
        const at = self.index(id) orelse return;
        const call = &self.running.items[at];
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

/// One agent of the tree: its session, lifecycle state machine, and display state.
pub const Node = struct {
    loop: *Loop,
    /// Null while a worker holds the session.
    session: ?*Session,
    machine: Agent = .{},
    /// Its id, as `Session.id` holds it.
    id: []const u8,
    /// The wire id of the call that started it. Empty for the root.
    call: []const u8 = "",
    /// The name of its definition. Empty for the root.
    name: []const u8 = "",
    /// Its task, for the user. Empty for the root.
    title: []const u8 = "",
    /// Ends its run.
    abort: *Latch,
    /// The `agent_end` message for UIs when it ends, made when it starts
    /// so that it cannot fail.
    end: ?protocol.Message = null,
    /// The agent that started it. Null for the root.
    parent: ?*Node = null,
    /// Events for its model. They go into the history before its next request.
    events: std.ArrayList(provider.Event) = .empty,
    /// Prompts for its next request. Only the root's take prompts, from UIs.
    queued: std.ArrayList([]const u8) = .empty,
    /// Prompts returned by `before_run_end` hooks, waiting for `show_prompts` and `take_input`.
    hook_prompts: Core.Prompts = .{},
    /// Set when a subagent reaches `.ended` and awaits removal outside `agents.all()` walks.
    pending_reply: ?Agent.Reply = null,
    /// When its run started, in Unix milliseconds. Null while idle.
    run_started_ms: ?i64 = null,
    /// A worker writes its summary (activity display).
    compacting: bool = false,
    /// A worker runs a manual compaction outside the `Agent` machine.
    manual_compact: bool = false,
    /// The text of its run's activity, as a tool set it. Null for "Working".
    activity_text: ?[]const u8 = null,
    /// Transient retry activity shown ahead of `activity_text` while retrying.
    retry_text: ?[]const u8 = null,
    /// Its reply so far, for a replay.
    streaming: Streaming = .{},
    /// Its history, for a replay. Null for the root, whose journal
    /// changes with the session.
    journal: ?*Journal = null,

    /// Whether its run, hooks, or manual compaction is active.
    fn isActive(self: *const Node) bool {
        return self.machine.busy() or self.manual_compact;
    }

    fn currentRunConst(self: *const Node) ?*const Run {
        return switch (self.machine.state) {
            .running => |*run| run,
            else => null,
        };
    }

    /// What UIs learn of a subagent. Borrows from it.
    fn describe(self: *const Node) protocol.Agent {
        const parent = self.parent.?;
        return .{
            .id = self.id,
            .parent = parent.id,
            .call = self.call,
            .name = self.name,
            .title = self.title,
        };
    }

    /// Sink used while the loop task holds `self.session`.
    fn directSink(self: *Node) ClientSink {
        return .{ .ctx = self, .sendFn = sendDirect };
    }

    /// Sink used while a worker task holds `self.session`.
    fn workerSink(self: *Node) ClientSink {
        return .{ .ctx = self, .sendFn = sendWorker };
    }

    fn sendDirect(ctx: *anyopaque, message: protocol.Message) bool {
        const self: *Node = @ptrCast(@alignCast(ctx));
        self.loop.received(self, message);
        return true;
    }

    fn sendWorker(ctx: *anyopaque, message: protocol.Message) bool {
        const self: *Node = @ptrCast(@alignCast(ctx));
        const core = self.loop.core;
        const event: AgentMessage = .{ .agent = self, .message = message };
        core.events.putUncancelable(core.io, .{ .agent_message = event }) catch unreachable;
        return true;
    }
};

const Streaming = struct {
    /// The time of the reply's `reply_start`.
    time: ?i64 = null,
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// `tool_call` messages.
    calls: std.ArrayList(protocol.Message) = .empty,

    fn clear(self: *Streaming, gpa: Allocator) void {
        self.time = null;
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
pub const Returned = struct { agent: *Node, session: *Session };

/// A message from the session of `agent`, which a worker holds.
pub const AgentMessage = struct { agent: *Node, message: protocol.Message };

/// A worker's answer to one of the returned session's jobs.
pub const Answer = struct { returned: Returned, event: Run.Event };

/// The agents of a tree, the root first. The first few take no heap memory,
/// so the list can always hold the root.
const Agents = struct {
    const inline_count = 8;

    first: [inline_count]*Node,
    storage: std.heap.BufferFirstAllocator,
    list: std.ArrayList(*Node),
    /// The list's memory can be in `first`, so the value must stay where `init`
    /// put it.
    pinned: *const Agents,

    /// Starts the list with the root, `first_agent`. The list takes more memory from `fallback`
    /// once it holds more than fit inline.
    fn init(self: *Agents, fallback: Allocator, first_agent: *Node) void {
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

    /// All agents in the order that they started.
    fn all(self: *const Agents) []const *Node {
        assert(self.pinned == self);
        assert(self.list.items.len > 0);
        return self.list.items;
    }

    fn add(self: *Agents, agent: *Node) Allocator.Error!void {
        assert(std.mem.findScalar(*Node, self.list.items, agent) == null);
        try self.list.append(self.allocator(), agent);
    }

    fn remove(self: *Agents, agent: *Node) void {
        assert(self.pinned == self);
        const index = std.mem.findScalar(*Node, self.list.items, agent).?;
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
    var buffer: [Core.max_queued][]const u8 = undefined;
    var self: Loop = .{
        .core = core,
        .problems = .{ .items = core.problems },
    };
    var root_agent: Node = .{
        .loop = &self,
        .session = root,
        .machine = .{ .max_retries = core.retry.max_retries },
        .id = root.id,
        .abort = &root.abort,
        .queued = .initBuffer(&buffer),
    };
    root.out = root_agent.directSink();
    self.agents.init(core.gpa, &root_agent);
    defer self.agents.deinit();
    defer self.problems.deinit();
    for (core.startup_events) |event| self.sendNotice(event.kind, event.text);
    defer root_agent.streaming.deinit(core.gpa);
    defer self.open_dialogs.deinit(core.gpa);
    defer actions.freeList(core.gpa, self.custom_actions);
    self.refreshCustomActions();
    self.publish();
    while (self.shouldContinue()) {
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
            .agent_message => |tagged| self.received(tagged.agent, tagged.message),
            .attached => |attached| {
                defer attached.deinit(core.gpa);
                self.workers.ended();
                self.finishAttach(attached);
            },
            .done => |member| {
                self.workers.ended();
                self.advanceAgent(member, .{ .hooks_ran = .end });
            },
            .started => |member| {
                self.workers.ended();
                self.advanceAgent(member, .{ .hooks_ran = .start });
            },
            .ending => |ending| {
                self.workers.ended();
                const member = ending.agent;
                assert(member.hook_prompts.len == 0);
                member.hook_prompts = ending.prompts;
                self.advanceAgentOnly(member, .{ .hooks_ran = .{ .before_end = @intCast(ending.prompts.len) } });
                for (member.hook_prompts.items()) |prompt| core.gpa.free(prompt);
                member.hook_prompts.len = 0;
                self.applyTreeChanges();
            },
            .run => |answered| {
                self.workers.ended();
                restore(answered.returned);
                self.workerAnswered(answered.returned.agent, answered.event);
            },
            .batch => |returned| {
                self.workers.ended();
                restore(returned);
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
            .root_moved => self.sendSession(),
            .worked => self.workers.ended(),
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
                const shown = self.rootAgent();
                if (!shown.isActive() or text.len == 0) {
                    self.setActivityText(shown, null);
                    core.gpa.free(text);
                } else {
                    self.setActivityText(shown, text);
                }
            },
            .retry_status => |maybe| {
                const shown = self.rootAgent();
                if (!shown.isActive()) {
                    self.setRetryText(shown, null);
                    if (maybe) |text| core.gpa.free(text);
                } else {
                    self.setRetryText(shown, maybe);
                }
            },
            .compacting => |now| {
                self.rootAgent().compacting = now;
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
            .inspect => |seen| self.inspect(seen),
            .trigger => |name| {
                defer core.gpa.free(name);
                _ = self.runNamedAction(name, "");
            },
            .sessions_listed => |listed| {
                self.workers.ended();
                switch (listed.result) {
                    .ok => |list| {
                        if (core.tree.recorded()) {
                            for (list) |*entry| {
                                if (std.mem.eql(u8, entry.id, core.tree.id)) entry.locked = false;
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
    assert(self.subagentCount() == 0);
    self.calls.deinit(core.gpa);
    for (root_agent.events.items) |event| event.deinit(core.gpa);
    root_agent.events.deinit(core.gpa);
    for (root_agent.hook_prompts.items()) |prompt| core.gpa.free(prompt);
    if (root_agent.activity_text) |text| core.gpa.free(text);
    if (root_agent.retry_text) |text| core.gpa.free(text);
    self.clients.deinit(core.gpa);
}

/// Whether the loop takes more events. It ends once the work that it
/// waits for ended.
fn shouldContinue(self: *Loop) bool {
    if (!self.ending) return true;
    if (self.anyRuns() or self.functions > 0 or self.deliveries > 0 or !self.workers.idle()) return true;
    if (self.subagentCount() > 0) return true;
    self.clients.close(self.core.gpa);
    return false;
}

/// Drops every reference to the connection `serial`.
fn forget(self: *Loop, serial: u32) void {
    self.clients.forget(self.core.gpa, serial);
    self.endIfAlone();
    if (self.restarting == serial) {
        self.restarting = null;
        self.core.restart.?.cancel(self.core.restart.?.ctx);
        self.wakeHeld();
    }
}

/// Gives the client of `serial` its whole state again, after it missed messages.
fn resync(self: *Loop, serial: u32) void {
    const index = self.clients.uiIndex(serial) orelse return self.resyncSubscriber(serial);
    const ui = self.clients.uis.items[index].peer;
    const before = self.clients.focus(ui);
    defer self.clients.unfocus(before);
    self.send(.resync);
    self.greet(ui);
    self.sendBindings();
    self.sendSession();
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
    self.announce(self.core.tree.id, self.selection());
    if (self.core.vars) |vars| if (vars.snapshot(self.core.gpa)) |all| {
        if (all.len > 0) self.send(.{ .vars = .{ .text = all } }) else self.core.gpa.free(all);
    } else |_| {};
}

fn resyncSubscriber(self: *Loop, serial: u32) void {
    const index = self.clients.subscriberIndex(serial) orelse return;
    const subscription = self.clients.subscriptions.items[index];
    subscription.peer.send(.resync, .exempt);
    self.catchUp(subscription.peer, self.agentWith(subscription.agent).?);
}

/// A copy of the run state of the agent `agent`, for tests.
pub const Inspect = struct {
    agent: []const u8,
    running: bool = false,
    started: bool = false,
    waiting_model: bool = false,
    /// The start of its reply so far.
    text: [16]u8 = undefined,
    text_len: usize = 0,
    done: std.Io.Event = .unset,

    pub fn streamed(self: *const Inspect) []const u8 {
        return self.text[0..self.text_len];
    }
};

fn inspect(self: *Loop, seen: *Inspect) void {
    defer seen.done.set(self.core.io);
    const agent = self.agentWith(seen.agent) orelse return;
    seen.running = agent.isActive();
    seen.started = agent.run_started_ms != null;
    seen.waiting_model = if (agent.currentRunConst()) |run| run.state == .waiting_model else false;
    const text = agent.streaming.text.items;
    seen.text_len = @min(text.len, seen.text.len);
    @memcpy(seen.text[0..seen.text_len], text[0..seen.text_len]);
}

/// Whether any agent runs or compacts.
fn anyRuns(self: *const Loop) bool {
    for (self.agents.all()) |agent| {
        if (agent.isActive()) return true;
    }
    return false;
}

/// Takes ownership of `text` and displays it instead of "Working".
fn setActivityText(self: *Loop, agent: *Node, text: ?[]const u8) void {
    if (agent.activity_text) |old| self.core.gpa.free(old);
    agent.activity_text = text;
    self.showActivity();
}

/// Takes ownership of `text` and displays it ahead of `activity_text`.
fn setRetryText(self: *Loop, agent: *Node, text: ?[]const u8) void {
    if (agent.retry_text) |old| self.core.gpa.free(old);
    agent.retry_text = text;
    self.showActivity();
}

/// Sends the status when the activity changed.
fn showActivity(self: *Loop) void {
    const root = self.rootAgent();
    const wanted: ?protocol.Activity = switch (self.catalog) {
        .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
        .idle => if (root.compacting) .{
            .text = "Compacting",
        } else if (root.isActive()) .{
            .text = root.retry_text orelse root.activity_text orelse "Working",
        } else null,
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

fn sessionInfo(self: *Loop) protocol.SessionInfo {
    const gpa = self.core.gpa;
    const id = gpa.dupe(u8, self.core.tree.id) catch return .{};
    const cwd = self.core.rootCwd(gpa) catch {
        gpa.free(id);
        return .{};
    };
    var preview: []u8 = &.{};
    for (self.core.tree.root.history.items(.message)) |message| {
        if (message == .user and message.user.len > 0) {
            preview = session_dirs.formatPreview(gpa, message.user) catch &.{};
            break;
        }
    }
    return .{
        .id = id,
        .cwd = cwd,
        .preview = preview,
        .status = self.status() catch .{},
    };
}

fn status(self: *Loop) error{OutOfMemory}!protocol.Status {
    var now: protocol.Status = .{ .blocked = self.open_dialogs.blocked() };
    if (self.rootAgent().run_started_ms) |ms| now.run = .{ .started_ms = ms };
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
    attached.usage = self.core.tree.usageReport();
    attached.dialogs = self.open_dialogs.copies(gpa);
    attached.agents = self.describeAgents() catch &.{};
    attached.queue = queue: {
        const list = gpa.alloc([]const u8, self.rootAgent().queued.items.len) catch break :queue &.{};
        var copied: usize = 0;
        for (self.rootAgent().queued.items) |prompt| {
            list[copied] = gpa.dupe(u8, prompt) catch continue;
            copied += 1;
        }
        break :queue gpa.realloc(list, copied) catch list[0..copied];
    };
    return attached;
}

/// Copies of what UIs learn of each subagent, in the order that they
/// started.
fn describeAgents(self: *Loop) Allocator.Error![]const protocol.Agent {
    const gpa = self.core.gpa;
    const list = try gpa.alloc(protocol.Agent, self.subagentCount());
    var made: usize = 0;
    errdefer {
        for (list[0..made]) |agent| agent.deinit(gpa);
        gpa.free(list);
    }
    for (self.agents.all()) |agent| {
        if (agent.parent == null) continue;
        list[made] = try wire.own(protocol.Agent, gpa, agent.describe());
        made += 1;
    }
    return list;
}

/// Tells the UI that a run of `agent` started now.
fn showRun(self: *Loop, agent: *Node) void {
    const now = std.Io.Clock.real.now(self.core.io).toMilliseconds();
    agent.run_started_ms = now;
    self.sendStatus();
}

/// Tracks the active tool call from its messages so actions route
/// without locking.
fn observe(self: *Loop, message: protocol.Message) void {
    switch (message) {
        .tool_start => |start| {
            self.calls.start(self.core.gpa, start, self.rootAgent()) catch return;
            self.publish();
        },
        .tool_output => |output| self.calls.show(self.core.gpa, output.call_id, output.text),
        .tool_result => |result| if (self.calls.end(self.core.gpa, result.call_id)) self.publish(),
        else => {},
    }
}

/// Handles `message` from the session of `agent`, which a worker holds.
fn received(self: *Loop, agent: *Node, message: protocol.Message) void {
    self.keep(agent, message);
    if (message == .tool_call) self.calls.addPending(self.core.gpa, message.tool_call.id, agent);
    const shown = reachesUis(agent, message);
    if (shown) self.observe(message);
    const root = self.rootAgent();
    self.clients.send(self.core.gpa, agent.id, if (shown and agent != root) root.id else null, message);
}

/// Keeps a copy of `message` when it is part of the reply of `agent`.
fn keep(self: *Loop, agent: *Node, message: protocol.Message) void {
    const gpa = self.core.gpa;
    const streaming = &agent.streaming;
    switch (message) {
        .reply_start => |reply| streaming.time = reply.time,
        .thinking_delta => |delta| streaming.thinking.appendSlice(gpa, delta) catch return,
        .text_delta => |delta| streaming.text.appendSlice(gpa, delta) catch return,
        .tool_call => |call| {
            if (call.parent != null) return;
            const copy: protocol.Message = .{ .tool_call = wire.own(@TypeOf(call), gpa, call) catch return };
            streaming.calls.append(gpa, copy) catch copy.deinit(gpa);
        },
        else => {},
    }
}

/// Whether the root's subscribers and the UIs get messages of the kind
/// `kind` from `agent`.
// TODO(jig-ui T-34): not the final design. UIs show a subagent's calls in
// the root's transcript, but not its text or prompts, until they
// subscribe to subagents.
fn reachesUis(agent: *const Node, kind: std.meta.Tag(protocol.Message)) bool {
    if (agent.parent == null) return true;
    return switch (kind) {
        .reply_start, .text_delta, .thinking_delta, .user_message => false,
        else => true,
    };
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
    if (self.calls.newest(self.rootAgent())) |call| for (call.actions) |action| {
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
    if (self.rootAgent().queued.items.len > 0) {
        buffer[count] = actions.recall;
        count += 1;
    }
    buffer[count] = if (self.rootAgent().isActive() or self.functions > 0) actions.interrupt else actions.compact;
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
    if (std.mem.eql(u8, name, actions.interrupt.name)) {
        const stopped = self.functions > 0;
        if (stopped) if (core.caller) |caller| caller.stop(caller.ctx);
        return self.interrupt(self.rootAgent()) or stopped;
    }
    if (std.mem.eql(u8, name, actions.recall.name)) {
        const root = self.rootAgent();
        if (root.queued.items.len == 0) return false;
        self.returnQueued(root);
        root.machine.queued = 0;
        self.publish();
        return true;
    }
    if (std.mem.eql(u8, name, actions.compact.name)) {
        if (self.rootAgent().isActive() or self.stopping or self.selection().isNone()) return false;
        return self.startCompact(args_json);
    }
    const call = self.calls.newest(self.rootAgent()) orelse return false;
    for (call.actions, 0..) |action, index| {
        if (!std.mem.eql(u8, action.name, name)) continue;
        const put = core.actions.putUncancelable(core.io, &.{@intCast(index)}, 0) catch 0;
        return put == 1;
    }
    return false;
}

fn rootAgent(self: *const Loop) *Node {
    for (self.agents.all()) |agent| {
        if (agent.parent == null) return agent;
    }
    unreachable;
}

fn subagentCount(self: *const Loop) usize {
    var count: usize = 0;
    for (self.agents.all()) |agent| count += @intFromBool(agent.parent != null);
    return count;
}

/// Whether `agent` runs, runs hooks or compacts.
fn isBusy(agent: *const Node) bool {
    return agent.isActive() or agent.session == null;
}

/// Ends the run of `agent`. The agents below it keep running. False when
/// it does not run.
fn interrupt(self: *Loop, agent: *Node) bool {
    if (!isBusy(agent)) return false;
    agent.abort.set(self.core.io);
    if (agent.session != null) self.advanceAgent(agent, .interrupt);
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
        .restart, .stop => {
            if (self.clients.isPending(incoming.from)) return self.fail(reply, .busy);
            if (self.clients.uiIndex(incoming.from.serial) == null) return self.fail(reply, .not_attached);

            if (self.restarting != null) {
                return self.fail(reply, .busy);
            }
        },
        else => {},
    }

    switch (request.method) {
        .submit => |prompt| if (self.agentWith(prompt.agent) != self.rootAgent()) {
            request.deinit(self.core.gpa);
            return self.fail(reply, .unknown_agent);
        },
        .run_action => |action| if (self.agentWith(action.agent) != self.rootAgent()) {
            request.deinit(self.core.gpa);
            return self.fail(reply, .unknown_agent);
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
            self.clients.removeUi(self.core.gpa, reply.to.serial);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.restarting = reply.to.serial;
            reply.to.mark();
        },
        .detach => self.detach(reply),
        .subscribe => |id| {
            defer self.core.gpa.free(id);
            self.subscribe(reply, id);
        },
        .unsubscribe => |id| {
            defer self.core.gpa.free(id);
            if (self.agentWith(id) == null) return self.fail(reply, .unknown_agent);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.answer(reply, .unsubscribe);
        },
        .status => self.answer(reply, .{ .status = self.sessionInfo() }),
        .stop => {
            self.answer(reply, .stop);
            self.clients.removeUi(self.core.gpa, reply.to.serial);
            self.clients.unsubscribe(self.core.gpa, reply.to.serial);
            self.stop();
            self.core.end();
        },
        .run_action => |action| {
            defer self.core.gpa.free(action.agent);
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
        .change_dir => |path| self.changeDir(reply, path),
        .switch_session => |target| self.switchSession(reply, target.id, target.cwd),
        // Only the shims ask, on the socket of the core.
        .sandbox_run => {
            request.deinit(self.core.gpa);
            self.fail(reply, .unsupported);
        },
        .submit => |prompt| {
            self.core.gpa.free(prompt.agent);
            self.submit(reply, prompt.text);
        },
        .interrupt => |id| {
            defer self.core.gpa.free(id);
            const agent = self.agentWith(id) orelse return self.fail(reply, .unknown_agent);
            self.answer(reply, .interrupt);
            _ = self.interrupt(agent);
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
    return self.anyRuns() or self.rootAgent().queued.items.len > 0 or jobs_run or self.subagentCount() > 0;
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
    const has_file = if (self.core.tree.root.journal) |journal| journal.hasFile() else false;
    const kept = if (self.core.tree.recorded() and has_file) self.core.tree.id else "";
    const err = replace.run(replace.ctx, kept, model, current.wanted);
    self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
}

fn selection(self: *Loop) Core.Selection {
    return self.core.selectionOf(&self.core.tree.root);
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
        const root_name = nameOf(core, core.tree.root.selection);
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
        break :swap .{ root_name, kept, core.tree.root.selection };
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
    if (self.core.tree.usageReport()) |report| self.send(.{ .usage = report });
    self.announce(core.tree.id, now);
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
    self.announce(Session.bareId(agent), selected);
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

/// Replays the history and the run state of `agent`.
fn replay(self: *Loop, agent: *Node) void {
    self.send(.replay_start);
    defer self.send(.replay_end);
    self.replayFile(agent) catch |err| self.cannotReplay(err);
    const gpa = self.core.gpa;
    for (agent.events.items) |event| {
        const copy = wire.own(
            @FieldType(protocol.Message, "event"),
            gpa,
            .{ .source = event.source, .text = event.text },
        ) catch continue;
        self.send(.{ .event = copy });
    }
    const streaming = &agent.streaming;
    if (streaming.time) |time| self.send(.{ .reply_start = .{ .time = time } });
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
        if (call.agent != agent) continue;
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

fn cannotReplay(self: *Loop, err: anyerror) void {
    var text: [128]u8 = undefined;
    self.sendNotice(.err, std.mem.print(&text, "cannot show the earlier conversation: {t}", .{err}) catch unreachable);
}

fn replayFile(self: *Loop, agent: *const Node) !void {
    const span = trace.begin("session.replay");
    defer span.end();
    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const journal = if (agent.parent == null) self.core.tree.root.journal else agent.journal;
    const file = try Journal.read(arena, try (journal orelse return).snapshot(arena));
    try self.replayRecords(arena, file);
}

fn replayRecords(self: *Loop, arena: Allocator, file: Journal.File) !void {
    const gpa = self.core.gpa;
    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path) |record| switch (record) {
        .user => |user| self.send(.{ .user_message = .{ .text = try gpa.dupe(u8, user.text), .time = user.time } }),
        .assistant => |assistant| {
            self.send(.{ .reply_start = .{ .time = assistant.time } });
            if (assistant.thinking.len > 0) self.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) self.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |call| {
                const raw: Journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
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
                    .body = shown.body,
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
                .body = result.body,
                .time = result.time,
            }) });
        },
        .nested_call => |nested| switch (nested.shown) {
            .nothing => {},
            .view => |view| {
                self.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = nested.call_id,
                    .parent = nested.parent_call_id,
                    .name = view.name orelse nested.name,
                    .summary = view.summary,
                    .body = view.body,
                }) });
                self.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                    .call_id = nested.call_id,
                    .is_error = nested.is_error,
                    .summary = nested.summary,
                    .body = nested.body,
                    .time = nested.time,
                }) });
            },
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
        .compaction => |done| self.send(.{ .compaction = .{
            .tokens_before = done.tokens_before,
            .tokens_after = done.tokens_after,
            .elapsed_ms = done.elapsed_ms,
        } }),
        .selection, .usage, .cwd => {},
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
    var req = request;
    const accept = req.accept;
    const seq = self.clients.queueAttach(gpa, id, reply.to, accept) catch {
        (Request{ .id = id, .method = .{ .attach = req } }).deinit(gpa);
        return self.fail(reply, .busy);
    };
    req.accept = &.{};
    if (req.options.text.len > 0 or req.actions.len > 0) {
        const hooks: Core.Attach = .{
            .seq = seq,
            .name = req.name,
            .options = req.options.text,
            .actions = req.actions,
        };
        if (self.workers.start(core.io, Core.attachWorker, .{ core, hooks })) {
            return;
        } else |err| switch (err) {
            // Without a task, the UI attaches without the hooks.
            error.ConcurrencyUnavailable => {},
        }
    }
    defer (Request{ .id = id, .method = .{ .attach = req } }).deinit(gpa);
    self.finishAttach(.{
        .seq = seq,
        .arena = null,
        .name = req.name,
        .options = req.options.text,
        .actions = req.actions,
    });
}

/// Sends the core's state to `ui`, which resyncs.
fn greet(self: *Loop, ui: Peer) void {
    self.sendStatus();
    const gpa = self.core.gpa;
    for (self.rootAgent().queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
    if (self.clients.subscriberIndex(ui.serial)) |index| {
        self.replayTo(ui, self.agentWith(self.clients.subscriptions.items[index].agent).?);
    }
    if (self.core.tree.usageReport()) |report| self.send(.{ .usage = report });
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
        pending.deinit(gpa);
        pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .busy } } } }, .exempt);
        return;
    };
    var reply = self.snapshot();
    reply.options = .{ .text = gpa.dupe(u8, attached.options) catch "" };
    const outcome: protocol.Response.Outcome = .{ .result = .{ .attach = reply } };
    pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = outcome } }, .exempt);
    if (self.bindingsMessage()) |bindings| pending.peer.send(bindings, .exempt);
    self.clients.uis.appendAssumeCapacity(.{ .peer = pending.peer, .accept = pending.accept });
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
    const cwd = self.core.rootCwd(gpa) catch {
        gpa.free(model);
        return .{ .model = "", .cwd = "" };
    };
    const id = gpa.dupe(u8, self.core.tree.id) catch "";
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
    const gpa = self.core.gpa;
    if (self.clients.pendingIndex(reply.to.serial)) |index| self.clients.dropAttach(gpa, index);
    self.clients.removeUi(gpa, reply.to.serial);
    self.clients.unsubscribe(gpa, reply.to.serial);
    reply.to.send(.{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } }, .exempt);
}

/// Ends a core that ends alone once no client is connected. Its runs stop,
/// and the journal keeps the session.
fn endIfAlone(self: *Loop) void {
    if (!self.core.ends_alone or self.clients.connections.items.len > 0 or self.stopping) return;
    self.stop();
    self.core.end();
}

/// Displays an event to the user and delivers it to the model per `raise`.
fn wake(self: *Loop, event: provider.Event) void {
    const gpa = self.core.gpa;
    if (event.dupe(gpa)) |shown| {
        self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
    } else |_| {}
    if (self.stopping) return event.deinit(gpa);
    const root = self.rootAgent();
    root.events.append(gpa, event) catch return event.deinit(gpa);
    if (root.manual_compact or self.restarting != null or self.selection().isNone()) return;
    self.advanceAgent(root, .event_added);
}

/// Starts a run for the events that wait, when the core is free. Events
/// wait while the answer to a restart is on its way, so the restart finds
/// the core idle.
fn wakeHeld(self: *Loop) void {
    const root = self.rootAgent();
    if (root.events.items.len == 0 or root.isActive() or root.machine.waiting_for_user) return;
    if (self.stopping or self.restarting != null or self.selection().isNone()) return;
    root.machine.events = @intCast(root.events.items.len - 1);
    self.advanceAgent(root, .event_added);
}

/// Adds the events that wait for `agent`, then `hook_prompts` and `queued`, to its history.
/// Takes ownership of both prompt lists.
fn takeInput(self: *Loop, agent: *Node, hook_prompts: Core.Prompts, queued: Core.Prompts) !void {
    const gpa = self.core.gpa;
    self.addEvents(agent) catch |err| {
        for (hook_prompts.items()) |prompt| gpa.free(prompt);
        for (queued.items()) |prompt| gpa.free(prompt);
        return err;
    };
    if (hook_prompts.len > 0) {
        agent.session.?.addPrompts(hook_prompts.items(), hook_prompts.time) catch |err| {
            for (queued.items()) |prompt| gpa.free(prompt);
            return err;
        };
    }
    if (queued.len > 0) {
        try agent.session.?.addPrompts(queued.items(), queued.time);
    }
}

/// Adds the events that wait for `agent` to its session's history.
fn addEvents(self: *Loop, agent: *Node) !void {
    const gpa = self.core.gpa;
    const waiting = &agent.events;
    defer waiting.clearRetainingCapacity();
    for (waiting.items, 0..) |event, index| {
        agent.session.?.addEvent(event) catch |err| {
            for (waiting.items[index + 1 ..]) |rest| rest.deinit(gpa);
            return err;
        };
    }
}

/// Takes the session of `spawn` and starts its run. Its reply wakes the
/// agent that started it.
fn startChild(self: *Loop, spawn: *Core.Spawn) void {
    const core = self.core;
    if (self.stopping) return answerSpawn(core, spawn, .stopping);
    if (self.subagentCount() >= core.limits.subagents) return answerSpawn(core, spawn, .full);
    const session = spawn.session;
    const child = core.gpa.create(Node) catch return answerSpawn(core, spawn, .out_of_memory);
    const id = session.id;
    const parent = if (session.caller) |caller| self.agentWith(caller).? else self.rootAgent();
    child.* = .{
        .loop = self,
        .session = session,
        .machine = .{ .max_retries = core.retry.max_retries },
        .id = id,
        .call = session.call_id,
        .name = session.agent.?.name,
        .title = session.title,
        .abort = &session.abort,
        .parent = parent,
        .journal = session.journal,
    };
    session.out = child.directSink();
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
    self.advanceAgentOnly(parent, .child_started);
    self.send(.{ .agent_start = added });
    answerSpawn(core, spawn, .started);
    self.advanceAgent(child, .{ .prompted = 0 });
}

fn answerSpawn(core: *Core, spawn: *Core.Spawn, outcome: Core.Spawn.Outcome) void {
    spawn.outcome = outcome;
    spawn.answered.set(core.io);
}

/// The agent with the id `id`.
fn agentWith(self: *Loop, id: []const u8) ?*Node {
    const bare = Session.bareId(id);
    for (self.agents.all()) |agent| {
        if (std.mem.eql(u8, agent.id, bare)) return agent;
    }
    return null;
}

/// Applies all pending child removals outside any walk over `agents.all()`.
fn applyTreeChanges(self: *Loop) void {
    while (self.nextEndedChild()) |child| {
        const reply = child.pending_reply.?;
        child.pending_reply = null;
        self.endChild(child, reply);
    }
}

fn nextEndedChild(self: *const Loop) ?*Node {
    for (self.agents.all()) |member| {
        if (member.parent != null and member.pending_reply != null) return member;
    }
    return null;
}

fn endChild(self: *Loop, agent: *Node, reply_kind: Agent.Reply) void {
    const gpa = self.core.gpa;
    const parent = agent.parent.?;
    const reply: ?provider.Event = if (reply_kind == .none) null else replyEvent(gpa, agent, reply_kind) catch reply: {
        self.sendNotice(.err, "out of memory; the reply of a subagent was lost");
        break :reply null;
    };
    for (agent.events.items) |event| event.deinit(gpa);
    agent.events.deinit(gpa);
    for (agent.hook_prompts.items()) |prompt| gpa.free(prompt);
    self.send(agent.end.?);
    self.clients.endSubscriptions(agent.id);
    self.agents.remove(agent);
    assert(agent.activity_text == null);
    assert(agent.retry_text == null);
    agent.streaming.deinit(gpa);
    agent.session.?.destroy();
    gpa.destroy(agent);

    var replied = false;
    if (reply) |event| {
        if (parent.parent == null) {
            if (event.dupe(gpa)) |shown| {
                self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
            } else |_| {}
        }
        if (self.stopping) {
            event.deinit(gpa);
        } else if (parent.events.append(gpa, event)) {
            const held = parent.parent == null and
                (parent.manual_compact or self.restarting != null or self.selection().isNone());
            if (!held) replied = true;
        } else |_| {
            event.deinit(gpa);
            self.sendNotice(.err, "out of memory; the reply of a subagent was lost");
        }
    }
    self.advanceAgentOnly(parent, .{ .child_ended = .{ .replied = replied } });
}

/// The event that tells the parent of `agent` that it ended, with its last reply.
fn replyEvent(gpa: Allocator, agent: *const Node, reply_kind: Agent.Reply) Allocator.Error!provider.Event {
    const session = agent.session.?;
    var reply: []const u8 = "";
    const messages = session.history.items(.message);
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        switch (messages[index]) {
            .assistant => |said| if (std.mem.trim(u8, said.text, &std.ascii.whitespace).len > 0) {
                reply = std.mem.trim(u8, said.text, &std.ascii.whitespace);
                break;
            },
            else => {},
        }
    }
    const ending: []const u8 = if (reply_kind == .out_of_memory)
        "the subagent ran out of memory"
    else if (session.abort.isSet())
        "the subagent was stopped"
    else
        session.problem.items;
    const number = session.number;
    const said = if (reply.len > 0)
        try gpa.print("agent {d} ended with this reply:\n\n{s}", .{ number, reply })
    else
        try gpa.print("agent {d} ended with no reply", .{number});
    defer gpa.free(said);
    const text = if (ending.len > 0) try gpa.print("{s}\n\n[{s}]", .{ said, ending }) else try gpa.dupe(u8, said);
    errdefer gpa.free(text);
    return .{ .source = try gpa.dupe(u8, "agent"), .text = text };
}

/// Advances `agent` through `initial` and applies any pending tree changes.
fn advanceAgent(self: *Loop, agent: *Node, initial: Agent.Event) void {
    self.advanceAgentOnly(agent, initial);
    self.applyTreeChanges();
}

/// Advances `agent` through `initial` without removing any agent from `agents`.
fn advanceAgentOnly(self: *Loop, agent: *Node, initial: Agent.Event) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    var next: ?Agent.Event = initial;
    while (next) |event| {
        const was_busy = agent.machine.busy();
        out.clearRetainingCapacity();
        agent.machine.handle(event, &out);
        if (!was_busy and agent.machine.busy()) self.startActivity(agent);
        next = self.executeAgent(agent, out.items);
        if (was_busy and !agent.machine.busy()) self.stopActivity(agent);
    }
}

fn startActivity(self: *Loop, agent: *Node) void {
    if (agent.activity_text) |old| self.core.gpa.free(old);
    agent.activity_text = null;
    if (agent.retry_text) |old| self.core.gpa.free(old);
    agent.retry_text = null;
    self.publish();
    if (agent.run_started_ms == null) self.showRun(agent);
    self.showActivity();
}

fn stopActivity(self: *Loop, agent: *Node) void {
    self.calls.endRun(self.core.gpa, agent);
    if (agent.session) |session| {
        if (session.run_context != null) session.release();
    }
    self.setActivityText(agent, null);
    self.setRetryText(agent, null);
    agent.run_started_ms = null;
    self.sendStatus();
    self.showActivity();
    self.publish();
}

fn executeAgent(self: *Loop, agent: *Node, commands: []const Agent.Command) ?Agent.Event {
    const core = self.core;
    for (commands, 0..) |command, index| switch (command) {
        .run_hooks => |hooks| switch (hooks) {
            .start => {
                if (!core.registry.hasRunStart()) return .{ .hooks_ran = .start };
                const run = agent.session.?.metadata();
                self.workers.start(core.io, workStart, .{ core, agent, run }) catch return .{ .hooks_ran = .start };
                return null;
            },
            .before_end => {
                if (agent.machine.out_of_memory or !core.registry.hasBeforeRunEnd()) {
                    return .{ .hooks_ran = .{ .before_end = 0 } };
                }
                const run = agent.session.?.metadata();
                self.workers.start(core.io, workBeforeEnd, .{ core, agent, run }) catch {
                    return .{ .hooks_ran = .{ .before_end = 0 } };
                };
                return null;
            },
            .end => {
                if (!core.registry.hasRunEnd()) return .{ .hooks_ran = .end };
                const run = agent.session.?.metadata();
                self.workers.start(core.io, workEnd, .{ core, agent, run }) catch return .{ .hooks_ran = .end };
                return null;
            },
        },
        .show_prompts => {
            agent.hook_prompts.time = self.clock();
            for (agent.hook_prompts.items()) |prompt| {
                const shown = core.gpa.dupe(u8, prompt) catch continue;
                self.received(agent, .{ .user_message = .{ .text = shown, .time = agent.hook_prompts.time } });
            }
        },
        .take_input => {
            const hook_prompts = agent.hook_prompts;
            agent.hook_prompts.len = 0;
            const session = agent.session.?;
            agent.abort.reset();
            if (session.run_context == null) {
                session.run_context = .{ .waited = null, .prompt_arena = .init(core.gpa) };
            }
            if (agent.machine.out_of_memory) {
                for (hook_prompts.items()) |prompt| core.gpa.free(prompt);
                return .out_of_memory;
            }
            const queued = self.takeQueued(agent);
            self.takeInput(agent, hook_prompts, queued) catch return .out_of_memory;
        },
        .return_prompts => {
            self.returnQueued(agent);
            self.publish();
        },
        .notice => |problem| switch (problem) {
            .continue_limit => {
                const msg = std.fmt.comptimePrint(
                    "before_run_end hooks continued a run {d} times in a row, so it ends",
                    .{max_continues},
                );
                self.sendNotice(.info, msg);
            },
            .interrupted => agent.session.?.notify(.interrupted, "interrupted"),
            .out_of_memory => {
                // The root goes on with the next prompt. A subagent ends, and its
                // reply says why.
                if (agent.parent == null) self.sendNotice(.err, "out of memory");
            },
        },
        .notify_parent => |reply| {
            if (agent.parent != null) agent.pending_reply = reply;
        },
        .remove => {
            if (agent.parent != null) assert(agent.pending_reply != null);
        },
        .run => |run_cmd| {
            if (self.executeRun(agent, run_cmd, commands[index + 1 ..])) |event| return event;
        },
    };
    return null;
}

fn executeRun(
    self: *Loop,
    agent: *Node,
    command: Run.Command,
    remaining: []const Agent.Command,
) ?Agent.Event {
    switch (command) {
        .compact, .wait_tools, .prepare, .stream, .wait_retry => {
            if (self.runCommand(agent, command)) |event| return .{ .run = event };
            return null;
        },
        .end_turn => {
            if (!self.core.registry.hasTurnEnd()) return .{ .run = .turn_ended };
            if (self.runCommand(agent, command)) |event| return .{ .run = event };
            return null;
        },
        .check => |index| {
            if (self.startCalls(agent, index)) |event| return .{ .run = event };
            return null;
        },
        .call => {
            if (self.continueCalls(agent, .run)) |event| return .{ .run = event };
            return null;
        },
        .change => {
            if (self.continueCalls(agent, .change)) |event| return .{ .run = event };
            return null;
        },
        .add_prompts => {
            // After an interrupt, queued prompts return to the user instead of steering.
            if (!agent.abort.isSet()) {
                const taken = self.takeQueued(agent);
                agent.session.?.addPrompts(taken.items(), taken.time) catch
                    return self.runOutOfMemory(agent, remaining);
            }
        },
        .add_events => self.addEvents(agent) catch return self.runOutOfMemory(agent, remaining),
        .end => {
            agent.session.?.release();
            agent.streaming.clear(self.core.gpa);
        },
        else => {
            const event = agent.session.?.execute(command) catch return self.runOutOfMemory(agent, remaining);
            if (event) |answered| return .{ .run = answered };
        },
    }
    return null;
}

/// Handles `OutOfMemory` from a `Run.Command`. When the current run already
/// emitted `.end` later in `remaining`, marks `out_of_memory` so `.end` still
/// releases the session and hooks wind down without panicking on state.
fn runOutOfMemory(self: *Loop, agent: *Node, remaining: []const Agent.Command) ?Agent.Event {
    for (remaining) |later| {
        if (later == .run and later.run == .end) {
            agent.machine.out_of_memory = true;
            if (agent.parent == null) self.sendNotice(.err, "out of memory");
            return null;
        }
    }
    return .{ .run = .out_of_memory };
}

fn runCommand(self: *Loop, agent: *Node, command: Run.Command) ?Run.Event {
    const io = self.core.io;
    const session = handOff(agent);
    self.workers.start(io, worker, .{ agent, session, command }) catch {
        restore(.{ .agent = agent, .session = session });
        session.notify(.err, "no task is free to run the request");
        return .out_of_memory;
    };
    return null;
}

/// Moves `agent`'s session to a worker. The loop cannot reach it until
/// `restore` puts it back.
fn handOff(agent: *Node) *Session {
    const session = agent.session.?;
    agent.session = null;
    session.out = agent.workerSink();
    return session;
}

fn restore(returned: Returned) void {
    assert(returned.agent.session == null);
    returned.session.out = returned.agent.directSink();
    returned.agent.session = returned.session;
}

fn worker(agent: *Node, session: *Session, command: Run.Command) void {
    const core = session.core;
    const event: Run.Event = if (session.execute(command)) |answered|
        answered.?
    else |err| switch (err) {
        error.OutOfMemory => .out_of_memory,
    };
    const answered: Answer = .{ .returned = .{ .agent = agent, .session = session }, .event = event };
    core.events.putUncancelable(core.io, .{ .run = answered }) catch unreachable;
}

fn workBatch(agent: *Node, session: *Session) void {
    const core = session.core;
    session.runStep(&session.batch.?);
    const returned: Returned = .{ .agent = agent, .session = session };
    core.events.putUncancelable(core.io, .{ .batch = returned }) catch unreachable;
}

fn workStart(core: *Core, agent: *Node, run: tools.Context.Metadata) void {
    core.registry.runStart(run, agent.abort, core.notifier());
    core.events.putUncancelable(core.io, .{ .started = agent }) catch unreachable;
}

fn workBeforeEnd(core: *Core, agent: *Node, run: tools.Context.Metadata) void {
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    var returned: std.ArrayList([]const u8) = .empty;
    const arena = arena_state.allocator();
    core.registry.beforeRunEnd(
        arena,
        run,
        agent.abort,
        core.notifier(),
        &returned,
    ) catch returned.clearRetainingCapacity();
    var prompts: Core.Prompts = .{};
    for (returned.items) |prompt| {
        if (prompts.len == prompts.buffer.len) break;
        prompts.buffer[prompts.len] = core.gpa.dupe(u8, prompt) catch break;
        prompts.len += 1;
    }
    core.events.putUncancelable(core.io, .{ .ending = .{ .agent = agent, .prompts = prompts } }) catch unreachable;
}

fn workEnd(core: *Core, agent: *Node, run: tools.Context.Metadata) void {
    core.registry.runEnd(run, agent.abort, core.notifier());
    core.events.putUncancelable(core.io, .{ .done = agent }) catch unreachable;
}

fn abortAll(self: *Loop) void {
    const core = self.core;
    core.status_lock.lockUncancelable(core.io);
    defer core.status_lock.unlock(core.io);
    for (core.sessions.items) |session| session.abort.set(core.io);
}

fn startCalls(self: *Loop, agent: *Node, index: u32) ?Run.Event {
    const session = agent.session.?;
    assert(session.batch == null);
    assert(index < session.run_context.?.stream.?.kept_calls.len);
    session.batch = Session.Batch.init(session, index) catch return .out_of_memory;
    return self.startStep(agent);
}

fn continueCalls(self: *Loop, agent: *Node, step: Session.Batch.Step) ?Run.Event {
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
fn startStep(self: *Loop, agent: *Node) ?Run.Event {
    const core = self.core;
    const session = agent.session.?;
    const batch = &session.batch.?;
    if (!batch.busy()) {
        if (batch.step == .change) batch.answer(Session.Batch.aborted);
        return stepEnded(agent);
    }
    _ = handOff(agent);
    self.workers.start(core.io, workBatch, .{ agent, session }) catch {
        restore(.{ .agent = agent, .session = session });
        batch.answer(switch (batch.step) {
            .check, .run => "not run: no task is free to run the call",
            .change => "the result is withheld: no task is free to run the hooks",
        });
        return stepEnded(agent);
    };
    return null;
}

fn stepEnded(agent: *Node) Run.Event {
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

fn workerAnswered(self: *Loop, agent: *Node, event: Run.Event) void {
    // The reply goes to the session file in this step, or is dropped.
    if (event == .streamed) agent.streaming.clear(self.core.gpa);
    if (agent.manual_compact) return self.compacted(event);
    if (self.stopping and !agent.machine.stopping) {
        if (event == .out_of_memory) {
            agent.machine.stopping = true;
            agent.machine.queued = 0;
        } else {
            self.advanceAgentOnly(agent, .stop);
            if (agent.machine.state != .running) return self.applyTreeChanges();
        }
    } else if (agent.session.?.abort.isSet() and !agent.machine.interrupted and event != .out_of_memory) {
        self.advanceAgentOnly(agent, .interrupt);
        if (agent.machine.state != .running) return self.applyTreeChanges();
    }
    var next = event;
    if (next == .streamed and next.streamed == .finished) {
        next.streamed.finished.events_pending = agent.events.items.len > 0;
    }
    self.advanceAgent(agent, .{ .run = next });
}

/// Ends a manual compaction.
fn compacted(self: *Loop, event: Run.Event) void {
    const root = self.rootAgent();
    root.manual_compact = false;
    var oom = event == .out_of_memory;
    if (!oom) {
        _ = root.session.?.execute(.record_summary) catch {
            oom = true;
        };
    }
    const aborted = root.session.?.abort.isSet();
    if (oom) {
        self.sendNotice(.err, "out of memory");
    } else if (aborted) {
        self.sendNotice(.interrupted, "interrupted");
    }
    root.session.?.release();
    root.streaming.clear(self.core.gpa);
    self.stopActivity(root);
    if (aborted or oom) {
        self.returnQueued(root);
        root.machine.waiting_for_user = true;
        return;
    }
    if (self.stopping) return;
    if (root.queued.items.len > 0) {
        self.advanceAgent(root, .{ .prompted = @intCast(root.queued.items.len) });
    } else {
        self.wakeHeld();
    }
}

fn checkModelAgain(self: *Loop) void {
    for (self.agents.all()) |agent| {
        const run = agent.currentRunConst() orelse continue;
        if (run.state != .waiting_model) continue;
        self.advanceAgentOnly(agent, .{ .run = .{ .model = agent.session.?.checkModel() } });
    }
    self.applyTreeChanges();
}

/// The current time in Unix milliseconds.
fn clock(self: *const Loop) i64 {
    return std.Io.Clock.real.now(self.core.io).toMilliseconds();
}

fn startCompact(self: *Loop, args_json: []const u8) bool {
    const root = self.rootAgent();
    assert(!root.isActive());
    assert(root.session.?.run_context == null);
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
    core.tree.root.abort.reset();
    root.session.?.run_context = .{
        .waited = null,
        .now = root.session.?.chosen(),
        .prompt_arena = .init(core.gpa),
        .instructions = instructions,
    };
    root.manual_compact = true;
    self.startActivity(root);
    if (self.runCommand(root, .{ .compact = .manual })) |event| self.compacted(event);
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
    const root = self.rootAgent();
    root.queued.appendBounded(prompt) catch {
        self.core.gpa.free(prompt);
        return self.fail(reply, .refused);
    };
    if (self.core.gpa.dupe(u8, prompt)) |copy| self.send(.{ .queued_prompt = copy }) else |_| {}
    if (root.isActive()) self.publish();
    self.answer(reply, .submit);
    if (!root.manual_compact) self.advanceAgent(root, .{ .prompted = 1 });
}

/// Drains all queued prompts and sends `prompt_start` for each.
fn takeQueued(self: *Loop, agent: *Node) Core.Prompts {
    if (agent.queued.items.len == 0) return .{};
    var taken: Core.Prompts = .{ .len = agent.queued.items.len, .time = self.clock() };
    @memcpy(taken.buffer[0..taken.len], agent.queued.items);
    agent.queued.clearRetainingCapacity();
    for (taken.items()) |prompt| {
        const text = self.core.gpa.dupe(u8, prompt) catch "";
        self.send(.{ .prompt_start = .{ .text = text, .time = taken.time } });
    }
    self.publish();
    return taken;
}

/// Ends the run and stops running action functions. The loop keeps running
/// until its workers are done, because they can still send to it.
fn stop(self: *Loop) void {
    const core = self.core;
    self.stopping = true;
    for (self.agents.all()) |agent| {
        for (agent.queued.items) |prompt| core.gpa.free(prompt);
        agent.queued.clearRetainingCapacity();
    }
    self.cancelDialogs();
    self.abortAll();
    if (core.caller) |caller| caller.stop(caller.ctx);
    for (self.agents.all()) |agent| {
        if (agent.session == null) continue;
        self.advanceAgentOnly(agent, .stop);
    }
    self.applyTreeChanges();
}

/// Sends the text of every queued prompt back and takes them off the queue.
fn returnQueued(self: *Loop, agent: *Node) void {
    const gpa = self.core.gpa;
    const taken = agent.queued.items;
    if (taken.len == 0) {
        return;
    }
    defer {
        for (taken) |prompt| gpa.free(prompt);
        agent.queued.clearRetainingCapacity();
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
    const id = gpa.dupe(u8, self.core.tree.id) catch return;
    const cwd = self.core.rootCwd(gpa) catch {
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
    const cwd_copy: ?[]u8 = if (all) null else core.gpa.dupe(u8, core.tree.root.place.cwd) catch {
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
    const list = session_dirs.list(core.gpa, core.io, root, cwd) catch |err| {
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
    return !self.busy() and self.functions == 0 and self.deliveries == 0 and self.workers.idle() and
        self.clients.pending.items.len == 0 and self.restarting == null;
}

const PreparedSession = struct {
    id: []const u8,
    cwd: []const u8,
    journal: *Journal,
    dir: std.Io.Dir,
    own_dir: ?std.Io.Dir,
    spill: tools.Context.Spill,
    loaded: ?Journal.Loaded = null,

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
        const opened = session_dirs.openDir(core.io, root, core.tree.root.place.cwd) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot open sessions directory: {t}",
                .{err},
            ) catch "cannot open sessions directory";
            return err;
        };
        own_dir = opened;
        break :blk opened;
    } else core.tree.session_dir.?;

    const id_buf = Journal.newId(core.io);
    const new_id = try gpa.dupe(u8, &id_buf);
    errdefer gpa.free(new_id);
    const new_cwd = try gpa.dupe(u8, core.tree.root.place.cwd);
    errdefer gpa.free(new_cwd);

    const new_journal = try gpa.create(Journal);
    errdefer gpa.destroy(new_journal);
    new_journal.createDeferred(gpa, core.io, dir, new_id, new_cwd) catch |err| {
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

    const new_cwd: []const u8 = if (target_cwd.len > 0 and !std.mem.eql(
        u8,
        target_cwd,
        core.tree.root.place.cwd,
    )) blk: {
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
    } else try gpa.dupe(u8, core.tree.root.place.cwd);
    errdefer gpa.free(new_cwd);

    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(core.io);
    const dir: std.Io.Dir = if (core.sessions_root) |root| blk: {
        const opened = session_dirs.openDirExisting(core.io, root, new_cwd) catch |err| {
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
    } else if (target_cwd.len == 0 and core.tree.session_dir != null)
        core.tree.session_dir.?
    else {
        err_msg.* = "sessions are not available";
        return error.FileNotFound;
    };

    const new_id = try gpa.dupe(u8, id);
    errdefer gpa.free(new_id);

    const new_journal = try gpa.create(Journal);
    errdefer gpa.destroy(new_journal);
    var damage: Journal.Damage = .{};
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

    const keeps_file = if (core.tree.root.journal) |journal| journal.memory == null else false;
    if (!keeps_file and core.tree.session_dir == null) {
        const id_buf = Journal.newId(core.io);
        const new_id = core.gpa.dupe(u8, &id_buf) catch {
            return self.failMessage(reply, .session_failed, "out of memory");
        };
        const place = core.placeFor(core.tree.root.place.cwd) catch |err| {
            core.gpa.free(new_id);
            return self.failMessage(reply, .session_failed, @errorName(err));
        };
        self.useSessionId(new_id);
        const changed: Core.SessionChange.Changed = if (core.on_session) |hook|
            hook.changed(hook.ctx, "", core.tree.root.place.cwd, null) catch .{}
        else
            .{};
        if (core.tree.root.journal) |journal| journal.clear();
        self.resetSession(place, .empty, core.tree.root.journal, 0, .{}, null);
        self.finishSessionSwitch(null, null, changed, place);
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
    const place = core.placeFor(prepared.cwd) catch |err| {
        prepared.deinit(core.gpa, core.io);
        return self.failMessage(reply, .session_failed, @errorName(err));
    };
    self.commitSession(prepared, place, .empty, 0, .{}, null);
    self.finishSessionSwitch(null, null, changed, place);
    self.answer(reply, .new_session);
}

fn changeDir(self: *Loop, reply: Reply, path: []const u8) void {
    const core = self.core;
    const gpa = core.gpa;
    defer gpa.free(path);
    if (!self.canSwitchSession()) return self.fail(reply, .busy);
    const root = &core.tree.root;
    const cwd = std.Io.Dir.path.resolveAlloc(gpa, &.{ root.place.cwd, path }) catch {
        return self.fail(reply, .busy);
    };
    defer gpa.free(cwd);
    var buffer: [256]u8 = undefined;
    const dir = std.Io.Dir.cwd().openDir(core.io, cwd, .{}) catch |err| {
        const message = std.mem.print(&buffer, "{s}: {t}", .{ path, err }) catch "not a directory";
        return self.failMessage(reply, .invalid, message);
    };
    dir.close(core.io);
    const old = root.place.cwd;
    root.enter(cwd) catch |err| {
        const message = std.mem.print(&buffer, "{s}: {t}", .{ path, err }) catch "cannot change directory";
        return self.failMessage(reply, .invalid, message);
    };
    self.sendSession();
    self.answer(reply, .change_dir);
    if (!core.registry.hasChangeDirectory()) return;
    const change: DirectoryChange = .{ .old = old, .new = root.place.cwd };
    self.workers.start(core.io, workChangeDirectory, .{ core, root, change }) catch {
        self.sendNotice(.err, "cannot run the change_directory hooks");
    };
}

/// Runs the `change_directory` hooks for the root agent's move. A session cannot
/// switch until they end, so `change` stays valid.
fn workChangeDirectory(core: *Core, root: *Session, change: DirectoryChange) void {
    core.registry.changeDirectory(root.metadata(), change, &root.abort, core.notifier());
    core.events.putUncancelable(core.io, .worked) catch unreachable;
}

fn switchSession(self: *Loop, reply: Reply, id: []const u8, target_cwd: []const u8) void {
    const core = self.core;
    const gpa = core.gpa;
    defer gpa.free(id);
    defer gpa.free(target_cwd);
    if (!self.canSwitchSession()) return self.fail(reply, .busy);
    if (id.len > 0 and std.mem.eql(u8, id, core.tree.id)) {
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
    const place = core.placeFor(prepared.cwd) catch |err| {
        prepared.deinit(gpa, core.io);
        const msg = std.mem.print(
            &err_buf,
            "cannot switch to directory {s}: {t}",
            .{ prepared.cwd, err },
        ) catch "cannot switch directory";
        return self.failMessage(reply, .session_failed, msg);
    };
    const loaded = prepared.loaded.?;

    // Ownership of `loaded.history` and `loaded.used` transfers to the core.
    gpa.free(loaded.id);
    const context_tokens: u64 = if (loaded.last_request) |last| last.usage.total() else 0;
    self.commitSession(prepared, place, loaded.history, context_tokens, loaded.used, loaded.last_request);
    if (loaded.last_request) |last| gpa.free(last.model);
    var gone: ?[]const u8 = null;
    defer if (gone) |text| gpa.free(text);
    if (loaded.cwd) |cwd| {
        defer gpa.free(cwd);
        core.tree.root.restoreCwd(cwd) catch |err| {
            gone = gpa.print("cannot work in {s}, the last directory of the session: {t}", .{ cwd, err }) catch null;
        };
    }

    var unknown: ?[]const u8 = null;
    defer if (unknown) |text| gpa.free(text);
    var new_selection: ?Core.Selection = null;
    const now = self.selection();
    const wanted: ?struct { model: []const u8, level: models.Level } = if (loaded.selection) |saved|
        .{ .model = saved.model, .level = saved.level }
    else if (place.model != null or (place.level != null and !now.isNone()))
        .{
            .model = place.model orelse core.full_names[now.model],
            .level = place.level orelse now.wanted,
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
            core.tree.root.selection = picked;
            new_selection = picked;
        } else {
            const of = if (loaded.selection != null) "the session" else "the default agent";
            unknown = gpa.print("the model {s} of {s} is not known", .{ saved.model, of }) catch null;
        }
    }

    self.finishSessionSwitch(new_selection, unknown, changed, core.tree.root.place);
    if (gone) |text| self.sendNotice(.err, text);
    self.answer(reply, .switch_session);
}

fn commitSession(
    self: *Loop,
    prepared: PreparedSession,
    place: *Place,
    history: Journal.History.Slice,
    context_tokens: u64,
    used: models.Used,
    last_request: ?Journal.Request,
) void {
    const core = self.core;
    const gpa = core.gpa;
    core.tree.releaseOwnSession();
    core.tree.own_session_dir = prepared.own_dir;
    core.tree.session_dir = prepared.dir;
    core.tree.own_spill = prepared.spill;
    core.tree.spill = prepared.spill;
    self.useSessionId(prepared.id);
    gpa.free(prepared.cwd);
    core.tree.next_agent.store(1, .monotonic);
    self.resetSession(place, history, prepared.journal, context_tokens, used, last_request);
}

/// Makes `id` the session id, which a new root takes. Takes ownership of `id`.
fn useSessionId(self: *Loop, id: []const u8) void {
    const core = self.core;
    core.status_lock.lockUncancelable(core.io);
    defer core.status_lock.unlock(core.io);
    core.gpa.free(core.tree.id);
    core.tree.id = id;
    core.tree.forgetEnterable();
}

/// Puts a new root with the core's session id in the place of the idle
/// root. Takes a user of `place`.
fn resetSession(
    self: *Loop,
    place: *Place,
    history: Journal.History.Slice,
    journal: ?*Journal,
    context_tokens: u64,
    used: models.Used,
    last_request: ?Journal.Request,
) void {
    const core = self.core;
    const gpa = core.gpa;
    const root_agent = self.rootAgent();
    const root = root_agent.session.?;
    assert(!root_agent.isActive());
    {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        const kept = root.selection;
        if (root.journal == journal) root.journal = null;
        root.deinit();
        root.* = .{
            .core = core,
            .id = core.tree.id,
            .history = history.toMultiArrayList(),
            .next_id = Session.nextId(history, journal),
            .context_tokens = context_tokens,
            .selection = kept,
            .seen = .init(gpa, place.cwd),
            .memory = .init(gpa),
            .place = place,
            .tree = core.tree,
        };
        root.useFile(journal);
        root.out = root_agent.directSink();
        root_agent.id = root.id;
    }
    core.tree.resetUsage(used, last_request);

    const root_events = &self.rootAgent().events;
    for (root_events.items) |event| event.deinit(gpa);
    root_events.clearRetainingCapacity();
    self.rootAgent().machine = .{ .max_retries = core.retry.max_retries };
    self.clients.dropKept(gpa);
    self.cancelDialogs();
}

fn finishSessionSwitch(
    self: *Loop,
    selection_changed: ?Core.Selection,
    unknown: ?[]const u8,
    changed: Core.SessionChange.Changed,
    place: *const Place,
) void {
    const gpa = self.core.gpa;
    self.problems.replace(gpa, changed.read, changed.problems) catch self.sendNotice(.err, "out of memory");
    self.problems.replace(gpa, place.read, place.problems) catch self.sendNotice(.err, "out of memory");
    self.sendSession();
    if (self.clients.uis.items.len > 0) {
        for (changed.problems) |problem| self.sendNotice(problem.kind, problem.text);
        for (place.problems) |problem| self.sendNotice(problem.kind, problem.text);
    }
    if (selection_changed) |picked| self.announce(self.core.tree.id, picked);
    self.clients.endSubscriptions(null);
    if (self.core.tree.usageReport()) |report| self.send(.{ .usage = report });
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
    self.clients.send(self.core.gpa, self.rootAgent().id, null, message);
}

fn respond(self: *Loop, reply: Reply, outcome: protocol.Response.Outcome) void {
    self.clients.respond(self.core.gpa, reply, outcome);
}

/// Replays the transcript of `agent` to `peer` only.
fn replayTo(self: *Loop, peer: Peer, agent: *Node) void {
    const before = self.clients.focus(peer);
    defer self.clients.unfocus(before);
    self.replay(agent);
}

/// Subscribes the client to the agent `id`. An agent of this tree that
/// ended gets a replay of its file and no subscription.
fn subscribe(self: *Loop, reply: Reply, id: []const u8) void {
    const gpa = self.core.gpa;
    const agent = self.agentWith(id) orelse return self.replayEnded(reply, id);
    const kept = gpa.dupe(u8, agent.id) catch return self.fail(reply, .busy);
    self.clients.subscribe(gpa, reply.to, kept) catch return self.fail(reply, .busy);
    self.answer(reply, .subscribe);
    self.catchUp(reply.to, agent);
}

/// Sends the transcript of `agent` to `peer` only, after the tree's state
/// when `peer` is not a UI, which has the state from its attach.
fn catchUp(self: *Loop, peer: Peer, agent: *Node) void {
    const gpa = self.core.gpa;
    const before = self.clients.focus(peer);
    defer self.clients.unfocus(before);
    if (self.clients.uiIndex(peer.serial) != null) return self.replay(agent);
    self.sendStatus();
    for (self.rootAgent().queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
    if (self.core.tree.usageReport()) |report| self.send(.{ .usage = report });
    self.announce(self.core.tree.id, self.selection());
    for (self.agents.all()) |each| {
        if (each.parent == null) continue;
        self.send(.{ .agent_start = wire.own(protocol.Agent, gpa, each.describe()) catch continue });
    }
    self.replay(agent);
}

/// Replays the file of the agent `id` of this tree, which ended, then
/// ends the subscription.
fn replayEnded(self: *Loop, reply: Reply, id: []const u8) void {
    const gpa = self.core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = self.endedAgentText(arena, id) orelse return self.fail(reply, .unknown_agent);
    self.answer(reply, .subscribe);
    const before = self.clients.focus(reply.to);
    defer self.clients.unfocus(before);
    self.send(.replay_start);
    if (Journal.read(arena, text)) |file| {
        self.replayRecords(arena, file) catch |err| self.cannotReplay(err);
    } else |err| self.cannotReplay(err);
    self.send(.replay_end);
    self.send(.{ .subscription_end = gpa.dupe(u8, id) catch return });
}

/// The file of the agent `id` of this tree. Null when the tree has no
/// such file.
fn endedAgentText(self: *Loop, arena: Allocator, id: []const u8) ?[]const u8 {
    const tree = self.core.tree;
    const dir = tree.session_dir orelse return null;
    if (!std.mem.startsWith(u8, id, tree.id)) return null;
    const rest = id[tree.id.len..];
    if (rest.len < 2 or rest[0] != '/') return null;
    const number = std.fmt.parseInt(u32, rest[1..], 10) catch return null;
    if (number == 0) return null;
    const path = arena.print("{s}/agents/{d}.jsonl", .{ tree.id, number }) catch return null;
    return dir.readFileAlloc(self.core.io, path, arena, .unlimited) catch null;
}

fn sendNotice(self: *Loop, kind: Notice.Kind, text: []const u8) void {
    const copy = self.core.gpa.dupe(u8, text) catch return;
    self.send(.{ .notice = .{ .kind = kind, .text = copy } });
}

const testing = std.testing;

var test_abort: Latch = .{};

test "the root takes no heap memory" {
    var root_agent: Node = .{ .loop = undefined, .session = null, .id = "", .abort = &test_abort };
    var agents: Agents = undefined;
    agents.init(testing.failing_allocator, &root_agent);
    defer agents.deinit();
    try testing.expectEqual(&root_agent, agents.all()[0]);
}

test "agents keep the order that they started in when some are removed" {
    var nodes: [20]Node = @splat(.{ .loop = undefined, .session = null, .id = "", .abort = &test_abort });
    var agents: Agents = undefined;
    agents.init(testing.allocator, &nodes[0]);
    defer agents.deinit();
    for (nodes[1..]) |*node| try agents.add(node);
    try testing.expectEqual(nodes.len, agents.all().len);

    agents.remove(&nodes[1]);
    agents.remove(&nodes[19]);
    agents.remove(&nodes[7]);
    try testing.expectEqual(nodes.len - 3, agents.all().len);
    try testing.expectEqual(&nodes[0], agents.all()[0]);
    try testing.expectEqual(&nodes[2], agents.all()[1]);
    try testing.expectEqual(&nodes[18], agents.all()[agents.all().len - 1]);
}

test "a full inline list reports running out of memory" {
    var nodes: [9]Node = @splat(.{ .loop = undefined, .session = null, .id = "", .abort = &test_abort });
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

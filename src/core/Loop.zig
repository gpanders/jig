//! The state of the loop task. No other task can reach it.

const std = @import("std");

const Borrowed = @import("../base/borrowed.zig").Borrowed;
const Latch = @import("../base/Latch.zig");
const deep = @import("../base/owned.zig");
const trace = @import("../base/trace.zig");
const tripwire = @import("../base/tripwire.zig");
const agents = @import("../prompt/agents.zig");
const actions = @import("../protocol/actions.zig");
const attachments = @import("../protocol/attachments.zig");
const content = @import("../protocol/content.zig");
const dialogs = @import("../protocol/dialog.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const Notice = protocol.Notice;
const Request = protocol.Request;
const ui_status = @import("../protocol/status.zig");
const wire = @import("../protocol/wire.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const session_dirs = @import("../session/dirs.zig");
const Journal = @import("../session/Journal.zig");
const AttachmentProvider = @import("../tools/registry.zig").AttachmentProvider;
const Converter = @import("../tools/registry.zig").Converter;
const DirectoryChange = @import("../tools/registry.zig").DirectoryChange;
const Dynamic = @import("../tools/registry.zig").Dynamic;
const Registry = @import("../tools/registry.zig").Registry;
const SessionStart = @import("../tools/registry.zig").SessionStart;
const SurfaceViewChange = @import("../tools/registry.zig").SurfaceViewChange;
const tools = @import("../tools/tools.zig");
const Agent = @import("Agent.zig");
const cache = @import("cache.zig");
const connection = @import("connection.zig");
const ContentQueue = @import("ContentQueue.zig");
const Core = @import("core.zig").Core;
const DeferredContent = @import("DeferredContent.zig");
const Outbox = @import("Outbox.zig");
const Session = @import("Session.zig");
const Surfaces = @import("Surfaces.zig");
const agent_tree = @import("tree.zig");
const Turn = @import("Turn.zig");
const Vars = @import("Vars.zig");

const ClientSink = protocol.Sink(protocol.Message);
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Peer = connection.Peer;
const Tree = agent_tree.Tree(*Node);

const log = std.log.scoped(.core);

const Loop = @This();

core: *Core,
clients: Clients = .{},
/// The id of the next prompt that joins a queue.
next_queue_ref: u32 = 0,
/// Connections that must finish delivering `restart` / `restarting` before exec.
restarting_marks: std.ArrayList(u32) = .empty,
/// The UI that requested an immediate restart; if it closes before receiving its
/// answer, the restart is cancelled.
restarting_requester: ?u32 = null,
/// A restart was requested and is waiting for the next safe point.
restart_pending: bool = false,
/// A forced restart is interrupting live work to exec immediately.
restart_forced: bool = false,
/// An in-place reload is currently being prepared on a worker task.
reloading: bool = false,
/// Retired reload generations wait for the next quiescent safe point.
has_retired_reload: bool = false,
/// Last `restart_pending` state and reason sent to attached UIs.
restart_broadcast_state: std.meta.Tag(protocol.RestartPending) = .none,
restart_reason_buf: [128]u8 = undefined,
restart_reason_len: usize = 0,
/// Every agent: its node, parent and state machine.
tree: Tree = undefined,
/// The core stops. The loop ends once its work ended.
ending: bool = false,
/// A child agent became quiescent since the loop last unloaded agents.
unload_pending: bool = false,
/// The worker tasks that the loop started (turns, jobs and UI attach).
workers: Workers = .{},
/// Tasks running `agent_quiescent` hooks, kept separate from `workers` so
/// yielding hooks do not block `agent_update` (`cwd`) or restarts.
quiescent_workers: Workers = .{},
/// Tasks started by idle cache warming, kept separate from `workers` so
/// waiting warm timers do not block `agent_update` (`cwd`) or reload reclamation.
warm_workers: Workers = .{},
/// Wait task group for per-agent quiescent idle compression and shutdown grace
/// timers, kept separate from `workers` so waiting timers do not block restart
/// safe points or reload reclamation.
idle_group: std.Io.Group = .init,
/// The agent whose `change_directory` hooks for an `agent_update` (`cwd`) run.
moving: ?*Node = null,
/// Separate latch for `agent_update` (`cwd`) hooks so interrupting a turn does not cut them.
change_dir_abort: Latch = .{},
/// Runs of the `session_start` hooks that have not ended. No turn starts until they end.
session_starts: u32 = 0,
/// Stops the `session_start` hooks on shutdown.
session_start_abort: Latch = .{},
/// Separate latch for in-flight prompt preparation (transcription and reference resolution).
prepare_abort: Latch = .{},
/// Active in-flight prompt preparation worker count, bounded by `max_prepare_workers`.
prepare_workers: u32 = 0,
/// Active in-flight transcription worker count, bounded by `max_transcribe_workers`.
transcribe_workers: u32 = 0,
/// Separate latch for in-flight attachment completion requests, set on shutdown.
complete_abort: Latch = .{},
/// Active in-flight attachment completion worker count, bounded by `max_complete_workers`.
complete_workers: u32 = 0,
/// Cached advertised attachment provider metadata, refreshed at startup and on reload.
attachment_providers: []const attachments.AttachmentProvider = &.{},
/// Stops the searches that run.
search_abort: Latch = .{},
/// The searches that run, at most `max_search_workers`.
search_workers: u32 = 0,
/// Stops the replays that run.
replay_abort: Latch = .{},
/// The replays that run, at most `max_replay_workers`.
replay_workers: u32 = 0,
/// Separate latch for `agent_quiescent` hooks, set only after the shutdown grace
/// period expires.
quiescent_abort: Latch = .{},
/// Surface ids whose `surface_view` hooks need to run next (deduplicated).
surface_view_dirty: std.ArrayList([]const u8) = .empty,
/// Whether a `surface_view` hook worker is currently running.
surface_view_busy: bool = false,
/// Abort latch for `surface_view` hooks, tripped on core shutdown.
surface_view_abort: Latch = .{},
/// The functions of actions that run.
functions: u32 = 0,
/// The replies that handlers of dialogs, other than those of the core, have
/// not handled yet.
deliveries: u32 = 0,
calls: Calls = .{},
/// Cached extension actions, refreshed at startup and on `.actions_changed`.
custom_actions: []const actions.Scoped = &.{},
/// The content that clients requested.
requested: ContentQueue = .{},
open_dialogs: Dialogs = .{},
/// The UI actions that wait for a reply, in the order they were sent.
open_actions: std.ArrayList(OpenAction) = .empty,
next_action: u32 = 1,
catalog: Core.CatalogState = .idle,
warmer: CacheWarmer = .{},
idle_timer: IdleTimer = .{},
quiescent_grace: GraceTimer = .{},
/// Fires at the earliest time limit of an agent's work.
work_timer: GraceTimer = .{},
idle_limit_timer: GraceTimer = .{},
/// How many agents in the tree leave it when their work ends.
ephemeral_agents: u32 = 0,
/// The highest agent number that `Journal.saveAgentNumber` saved.
saved_number: u32 = 0,
/// Whether an agent waits to be stopped because it reached a limit.
limit_reached: bool = false,
/// Whether any agent has wait-job progress to flush.
wait_progress_dirty: bool = false,
/// When the loop started, in Unix milliseconds.
started_ms: i64 = 0,

/// Grace period given to running `agent_quiescent` hooks before core shutdown
/// aborts them.
pub const quiescent_grace_ns: u64 = 2 * std.time.ns_per_s;

const GraceTimer = struct {
    generation: u64 = 0,
    cancel: ?*Core.WarmCancel = null,
};

const IdleTimer = struct {
    generation: u64 = 0,
    due_ns: i96 = 0,
    cancel: ?*Core.WarmCancel = null,
};

const CacheWarmer = struct {
    generation: u64 = 0,
    cancel: ?*Core.WarmCancel = null,
    phase: protocol.CacheWarmingInfo.State = .idle,
    reason: ?protocol.CacheWarmingInfo.Reason = null,
    next_fire_ns: i96 = 0,
    idle_since_ns: i96 = 0,
    prefix_tokens: u64 = 0,
    spent_usd: f64 = 0,
    total_pings: u32 = 0,
    total_cost_usd: f64 = 0,
};

/// How many times in a row `before_turn_end` hooks can continue a turn.
pub const max_continues = Agent.max_continues;

pub const Reply = struct { id: protocol.RequestId, to: Peer };

/// How many UI actions can wait for a reply at once.
pub const max_open_actions = 64;

const OpenAction = struct {
    /// The id in `action_run`.
    id: u32,
    call: u32,
    serial: u32,
    /// The name of the UI. Owned.
    ui: []const u8,
    handler: ?Core.UiResultHandler,
};

/// An open connection.
const Connection = struct {
    serial: u32,
    /// Whether it attached as a UI. Stays set after a detach.
    ui: bool = false,
};

/// The connections and the UIs and subscribers among them.
const Clients = struct {
    /// The attached UIs, in the order they attached.
    uis: std.ArrayList(Ui) = .empty,
    /// At most one for each client and agent, and one for every agent.
    subscriptions: std.ArrayList(Subscription) = .empty,
    /// The only connection that gets messages while one client recovers,
    /// attaches or gets a replay.
    only: ?Peer = null,
    /// The subscription that a replay to `only` belongs to. Borrowed.
    only_agent: ?[]const u8 = null,
    /// The events that `only` gets.
    only_events: Events = .full,
    /// The connections that sent a request and did not close.
    connections: std.ArrayList(Connection) = .empty,
    /// Whether the messages sent now count toward the outbox's limit.
    budget: Outbox.Budget = .limited,
    /// The UIs whose ui_attach hooks run.
    pending: std.ArrayList(PendingAttach) = .empty,
    attach_seq: u32 = 0,
    /// The notices that no attached UI got, oldest first, for the next one.
    unseen: std.ArrayList(Notice) = .empty,
    /// Returned prompts that no attached UI got, for the next one.
    returned: ?ReturnedPrompts = null,
    /// Borrowed from `Loop.custom_actions`, used to filter `.actions` per UI.
    custom_actions: []const actions.Scoped = &.{},
    /// Content of the surface that is being sent.
    offer: ?DeferredContent.Offer = null,
    /// Whether the results sent now belong to calls of a reply that the
    /// session did not record.
    dropping: bool = false,

    const ReturnedPrompts = struct {
        text: []const u8,
        items: []const attachments.PromptAttachment = &.{},

        fn deinit(self: ReturnedPrompts, gpa: Allocator) void {
            gpa.free(self.text);
            attachments.deinitSubmitted(gpa, self.items);
        }

        /// Joins the texts with a blank line and rebases the second prompt's
        /// attachment ranges. Takes ownership of both values, except when it
        /// returns an error.
        fn join(gpa: Allocator, first: ReturnedPrompts, second: ReturnedPrompts) Allocator.Error!ReturnedPrompts {
            const sep_len: usize = if (first.text.len == 0 or second.text.len == 0) 0 else 2;
            const text = if (sep_len == 0)
                try std.mem.concat(gpa, u8, &.{ first.text, second.text })
            else
                try std.mem.join(gpa, "\n\n", &.{ first.text, second.text });
            errdefer gpa.free(text);
            const items = try gpa.alloc(attachments.PromptAttachment, first.items.len + second.items.len);
            @memcpy(items[0..first.items.len], first.items);
            @memcpy(items[first.items.len..], second.items);
            const offset: u32 = @intCast(@min(first.text.len + sep_len, std.math.maxInt(u32)));
            attachments.rebaseSubmitted(items[first.items.len..], offset);
            for ([_]ReturnedPrompts{ first, second }) |joined| {
                gpa.free(joined.text);
                gpa.free(joined.items);
            }
            return .{ .text = text, .items = items };
        }
    };

    const max_unseen = 16;

    const Ui = struct {
        peer: Peer,
        /// UI name from `attach` (such as `"tui"` or `"web"`). Owned.
        name: []const u8 = "",
        /// Priority-ordered MIME types accepted by this UI in tool bodies (`text/plain` is the fallback). Owned.
        accept: []const []const u8 = &.{},
        /// UI actions declared in `attach.actions`. Owned.
        actions: []const []const u8 = &.{},
        /// Default options JSON from `attach.options.text` for live reload. Owned.
        raw_options: []const u8 = "",
        /// Option map paths from `attach.option_maps` for live reload. Owned.
        option_maps: []const []const u8 = &.{},
        /// Notices from its attach, for its first subscription. Owned.
        notes: []const Notice = &.{},

        fn hasAction(self: Ui, name: []const u8) bool {
            for (self.actions) |entry| {
                if (std.mem.eql(u8, entry, name)) return true;
            }
            return false;
        }

        fn deinit(self: Ui, gpa: Allocator) void {
            gpa.free(self.name);
            deep.deinit(gpa, self.accept);
            deep.deinit(gpa, self.actions);
            gpa.free(self.raw_options);
            deep.deinit(gpa, self.option_maps);
            deep.deinit(gpa, self.notes);
        }
    };

    const Events = std.enums.EnumSet(protocol.Event);

    /// A client that gets an agent's transcript.
    const Subscription = struct {
        peer: Peer,
        /// Owned. Null for every agent.
        agent: ?[]const u8,
        /// The messages that the client gets.
        events: Events = .full,
        /// Whether the client gets replies as they stream.
        stream: bool = true,

        fn covers(self: Subscription, agent: []const u8) bool {
            return if (self.agent) |own| std.mem.eql(u8, own, agent) else true;
        }

        fn isFor(self: Subscription, serial: u32, agent: ?[]const u8) bool {
            if (self.peer.serial != serial) return false;
            const own = self.agent orelse return agent == null;
            return std.mem.eql(u8, own, agent orelse return false);
        }

        fn deinit(self: Subscription, gpa: Allocator) void {
            if (self.agent) |agent| gpa.free(agent);
        }
    };

    /// The clients that a message goes to.
    const Audience = union(enum) {
        /// The subscriptions to the agent with this id.
        transcript: []const u8,
        /// Each connection with a subscription, once.
        session,
        /// Each connection subscribed to one of these agents, once.
        agents: []const []const u8,
    };

    /// An attach that waits on `ui_attach` hooks. Its UI gets nothing else
    /// from the session until the response.
    const PendingAttach = struct {
        id: protocol.RequestId,
        peer: Peer,
        seq: u32,
        /// UI name from `attach`. Owned until moved into `Ui` or freed on cancel/drop.
        name: []const u8 = "",
        /// Owned until moved into `Ui` or freed on cancel/drop.
        accept: []const []const u8 = &.{},
        /// UI actions declared in `attach.actions`. Owned until moved into `Ui`.
        actions: []const []const u8 = &.{},
        /// Default options JSON from `attach.options.text`. Owned until moved into `Ui`.
        raw_options: []const u8 = "",
        /// Option map paths from `attach.option_maps`. Owned until moved into `Ui`.
        option_maps: []const []const u8 = &.{},

        fn deinit(self: PendingAttach, gpa: Allocator) void {
            gpa.free(self.name);
            deep.deinit(gpa, self.accept);
            deep.deinit(gpa, self.actions);
            gpa.free(self.raw_options);
            deep.deinit(gpa, self.option_maps);
        }
    };

    fn deinit(self: *Clients, gpa: Allocator) void {
        for (self.unseen.items) |notice| (protocol.Message{ .notice = notice }).deinit(gpa);
        self.unseen.deinit(gpa);
        if (self.returned) |ret| ret.deinit(gpa);
        for (self.subscriptions.items) |subscription| subscription.deinit(gpa);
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
        if (self.connection(serial) != null) return;
        try self.connections.append(gpa, .{ .serial = serial });
    }

    fn connection(self: *Clients, serial: u32) ?*Connection {
        for (self.connections.items) |*each| if (each.serial == serial) return each;
        return null;
    }

    /// Whether a connection that is or was an attached UI is open.
    fn hasUiConnection(self: *const Clients) bool {
        for (self.connections.items) |each| if (each.ui) return true;
        return false;
    }

    fn drop(self: *Clients, gpa: Allocator, serial: u32) void {
        for (self.connections.items, 0..) |each, index| {
            if (each.serial != serial) continue;
            _ = self.connections.swapRemove(index);
            break;
        }
        self.removeUi(gpa, serial);
        if (self.pendingIndex(serial)) |index| self.pending.orderedRemove(index).deinit(gpa);
        self.unsubscribeAll(gpa, serial);
    }

    /// Fails each attach that waits and detaches each UI.
    fn close(self: *Clients, gpa: Allocator) void {
        while (self.pending.items.len > 0) self.dropAttach(gpa, 0);
        for (self.uis.items) |ui| ui.deinit(gpa);
        self.uis.clearRetainingCapacity();
    }

    const Focus = struct { only: ?Peer, agent: ?[]const u8, events: Events, budget: Outbox.Budget };

    /// Sends the messages of `events` that follow only to `peer`, outside the
    /// outbox's limit, until `unfocus`. Its transcript messages belong to the
    /// subscription to `agent`. Returns what `unfocus` takes.
    fn focus(self: *Clients, peer: Peer, agent: ?[]const u8, events: Events) Focus {
        const before: Focus = .{
            .only = self.only,
            .agent = self.only_agent,
            .events = self.only_events,
            .budget = self.budget,
        };
        self.only = peer;
        self.only_agent = agent;
        self.only_events = events;
        self.budget = .exempt;
        return before;
    }

    fn unfocus(self: *Clients, before: Focus) void {
        self.only = before.only;
        self.only_agent = before.agent;
        self.only_events = before.events;
        self.budget = before.budget;
    }

    /// The events that the connection `serial` selects for `agent`, or in any
    /// of its subscriptions when `agent` is null. All events when it has no
    /// subscription.
    fn selected(self: *const Clients, serial: u32, agent: ?[]const u8) Events {
        if (!self.isSubscriber(serial)) return .full;
        var events: Events = .empty;
        for (self.subscriptions.items) |subscription| {
            if (subscription.peer.serial != serial) continue;
            if (if (agent) |id| subscription.covers(id) else true) events.setUnion(subscription.events);
        }
        return events;
    }

    /// Makes `subscription` one of its connection's, in place of its earlier
    /// one for the same agent. Takes ownership of `subscription`.
    fn subscribe(self: *Clients, gpa: Allocator, subscription: Subscription) Allocator.Error!void {
        errdefer subscription.deinit(gpa);
        for (self.subscriptions.items) |*each| {
            if (!each.isFor(subscription.peer.serial, subscription.agent)) continue;
            each.deinit(gpa);
            each.* = subscription;
            return;
        }
        try self.subscriptions.append(gpa, subscription);
    }

    /// Adds an attach that waits on its hooks. Returns its sequence number.
    fn queueAttach(
        self: *Clients,
        gpa: Allocator,
        id: protocol.RequestId,
        peer: Peer,
        request: @FieldType(Request.Method, "attach"),
    ) Allocator.Error!u32 {
        const ui = try deep.dupe(gpa, .{
            .name = request.name,
            .accept = request.accept,
            .actions = request.actions,
            .raw_options = request.options.text,
            .option_maps = request.option_maps,
        });
        errdefer deep.deinit(gpa, ui);
        const seq = self.attach_seq +% 1;
        try self.pending.append(gpa, .{
            .id = id,
            .peer = peer,
            .seq = seq,
            .name = ui.name,
            .accept = ui.accept,
            .actions = ui.actions,
            .raw_options = ui.raw_options,
            .option_maps = ui.option_maps,
        });
        self.attach_seq = seq;
        if (self.connection(peer.serial)) |open| open.ui = true;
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

    /// Whether `ui` is attached or attaches now.
    fn isAttached(self: *const Clients, ui: Peer) bool {
        return self.isUi(ui.serial);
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
        if (self.uiIndex(serial)) |index| return self.uis.items[index].accept;
        if (self.pendingIndex(serial)) |index| return self.pending.items[index].accept;
        return &.{};
    }

    fn uiName(self: *const Clients, serial: u32) ?[]const u8 {
        if (self.uiIndex(serial)) |index| return self.uis.items[index].name;
        if (self.pendingIndex(serial)) |index| return self.pending.items[index].name;
        return null;
    }

    fn pendingIndex(self: *const Clients, serial: u32) ?usize {
        for (self.pending.items, 0..) |pending, index| if (pending.peer.serial == serial) return index;
        return null;
    }

    fn isSubscriber(self: *const Clients, serial: u32) bool {
        for (self.subscriptions.items) |subscription| if (subscription.peer.serial == serial) return true;
        return false;
    }

    fn removeUi(self: *Clients, gpa: Allocator, serial: u32) void {
        if (self.uiIndex(serial)) |index| self.uis.orderedRemove(index).deinit(gpa);
    }

    /// Ends the subscription of `serial` to `agent`, or the one to every
    /// agent when `agent` is null.
    fn unsubscribe(self: *Clients, gpa: Allocator, serial: u32, agent: ?[]const u8) void {
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (!subscription.isFor(serial, agent)) continue;
            return self.subscriptions.orderedRemove(index).deinit(gpa);
        }
    }

    fn unsubscribeAll(self: *Clients, gpa: Allocator, serial: u32) void {
        var index: usize = 0;
        while (index < self.subscriptions.items.len) {
            if (self.subscriptions.items[index].peer.serial != serial) {
                index += 1;
                continue;
            }
            self.subscriptions.orderedRemove(index).deinit(gpa);
        }
    }

    /// Sends a response to the client that asked, unless its connection closed.
    fn respond(self: *Clients, gpa: Allocator, reply: Reply, outcome: protocol.Response.Outcome) void {
        const message: protocol.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
        if (self.connection(reply.to.serial) == null) {
            return message.deinit(gpa);
        }
        reply.to.send(message, self.budget);
    }

    /// Sends a message of the agent `agent`. Its transcript goes to the
    /// subscriptions to it, and any other message once to each subscribed
    /// connection. Keeps recent notices and returned prompts that no attached
    /// UI gets for the next one.
    fn send(self: *Clients, gpa: Allocator, agent: []const u8, message: protocol.Message) void {
        if (self.only) |peer| {
            return self.sendOnly(gpa, peer, if (forAgent(message)) self.only_agent else null, message);
        }
        const audience: Audience = if (forAgent(message))
            .{ .transcript = agent }
        else if (message == .notice and message.notice.agents.len > 0)
            .{ .agents = message.notice.agents }
        else
            .session;
        self.sendOrKeep(gpa, audience, message);
    }

    /// Notes that a message of kind `tag` of the agent `agent` was lost for
    /// each client that `send` would send it to.
    fn lose(self: *Clients, agent: []const u8, tag: std.meta.Tag(protocol.Message)) void {
        if (self.only) |peer| {
            if (self.onlyGets(tag)) peer.lose(tag);
            return;
        }
        const audience: Audience = if (forAgent(tag)) .{ .transcript = agent } else .session;
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (self.inAudience(audience, tag, index)) subscription.peer.lose(tag);
        }
    }

    /// Sends `message` to the subscribers of `agent` only.
    fn sendToAgent(self: *Clients, gpa: Allocator, agent: []const u8, message: protocol.Message) void {
        if (self.only) |peer| return self.sendOnly(gpa, peer, self.only_agent, message);
        self.sendOrKeep(gpa, .{ .transcript = agent }, message);
    }

    /// Sends returned prompt text to `to_serial` (if connected) and clears
    /// the queued prompts `refs` on every other subscriber of `agent`. Takes
    /// ownership of `refs`, `text`, and `items`.
    fn sendReturned(
        self: *Clients,
        gpa: Allocator,
        agent: []const u8,
        refs: []const u32,
        text: []const u8,
        items: []const attachments.PromptAttachment,
        to_serial: ?u32,
    ) void {
        const serial = to_serial orelse {
            return self.sendToAgent(gpa, agent, .{
                .prompts_returned = .{ .queue_refs = refs, .text = text, .attachments = items },
            });
        };
        if (self.only != null or !self.selects(serial, agent, .prompts_returned) or !self.isUi(serial)) {
            return self.sendToAgent(gpa, agent, .{
                .prompts_returned = .{ .queue_refs = refs, .text = text, .attachments = items },
            });
        }
        {
            self.subscriptions.lockPointers();
            defer self.subscriptions.unlockPointers();
            var delivered_to_sender = false;
            for (self.subscriptions.items, 0..) |sub, index| {
                if (!self.inAudience(.{ .transcript = agent }, .prompts_returned, index)) continue;
                if (sub.peer.serial == serial) {
                    delivered_to_sender = true;
                    sub.peer.sendFor(agent, .{
                        .prompts_returned = .{ .queue_refs = refs, .text = text, .attachments = items },
                    }, self.budget);
                } else {
                    const copy = gpa.dupe(u32, refs) catch {
                        sub.peer.lose(.prompts_returned);
                        continue;
                    };
                    sub.peer.sendFor(agent, .{
                        .prompts_returned = .{ .queue_refs = copy, .text = "" },
                    }, self.budget);
                }
            }
            if (!delivered_to_sender) {
                gpa.free(refs);
                gpa.free(text);
                attachments.deinitSubmitted(gpa, items);
            }
        }
    }

    /// Whether the connection `serial` selects `event` for `agent`.
    fn selects(self: *const Clients, serial: u32, agent: []const u8, event: protocol.Event) bool {
        for (self.subscriptions.items) |subscription| {
            if (subscription.peer.serial == serial and subscription.covers(agent) and
                subscription.events.contains(event)) return true;
        }
        return false;
    }

    /// Whether the only client gets messages of kind `tag`.
    fn onlyGets(self: *const Clients, tag: std.meta.Tag(protocol.Message)) bool {
        return self.only_events.contains(protocol.Event.of(tag) orelse return true);
    }

    fn sendOnly(self: *Clients, gpa: Allocator, peer: Peer, agent: ?[]const u8, message: protocol.Message) void {
        if (!self.onlyGets(message)) return message.deinit(gpa);
        self.sendLast(gpa, .{ .peer = peer, .agent = agent }, message);
    }

    fn sendOrKeep(self: *Clients, gpa: Allocator, audience: Audience, message: protocol.Message) void {
        const keeps = (message == .notice or message == .prompts_returned) and !self.reachesUi(audience, message);
        if (!keeps) {
            if (!self.sendAll(gpa, audience, message)) message.deinit(gpa);
            return;
        }
        if (wire.own(protocol.Message, gpa, message)) |copy| {
            if (!self.sendAll(gpa, audience, copy)) copy.deinit(gpa);
        } else |_| for (self.subscriptions.items, 0..) |subscription, index| {
            if (self.inAudience(audience, message, index)) subscription.peer.lose(message);
        }
        switch (message) {
            .notice => |notice| self.keepUnseen(gpa, notice),
            .prompts_returned => |ret| {
                gpa.free(ret.queue_refs);
                self.keepReturned(gpa, .{ .text = ret.text, .items = ret.attachments });
            },
            else => unreachable,
        }
    }

    /// Whether the connection `serial` is an attached UI, or attaches now.
    fn isUi(self: *const Clients, serial: u32) bool {
        return self.uiIndex(serial) != null or self.pendingIndex(serial) != null;
    }

    fn reachesUi(self: *const Clients, audience: Audience, tag: std.meta.Tag(protocol.Message)) bool {
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (self.isUi(subscription.peer.serial) and self.inAudience(audience, tag, index)) return true;
        }
        return false;
    }

    /// Whether the subscription at `index` is the one through which its
    /// connection gets a message of kind `tag` to `audience`.
    fn inAudience(
        self: *const Clients,
        audience: Audience,
        tag: std.meta.Tag(protocol.Message),
        index: usize,
    ) bool {
        const subscription = self.subscriptions.items[index];
        if (!takes(audience, tag, subscription)) return false;
        for (self.subscriptions.items[0..index]) |earlier| {
            if (earlier.peer.serial == subscription.peer.serial and takes(audience, tag, earlier)) return false;
        }
        return true;
    }

    fn takes(audience: Audience, tag: std.meta.Tag(protocol.Message), subscription: Subscription) bool {
        if (protocol.Event.of(tag)) |event| if (!subscription.events.contains(event)) return false;
        return switch (audience) {
            .transcript => |agent| subscription.covers(agent),
            .session => true,
            .agents => |list| if (subscription.agent) |agent| listed(list, agent) else true,
        };
    }

    /// Sends `message` to each client of `audience` once. Returns false,
    /// and keeps `message`, when there is none.
    fn sendAll(self: *Clients, gpa: Allocator, audience: Audience, message: protocol.Message) bool {
        if (message == .tool_call or message == .tool_result) {
            return self.sendFiltered(gpa, audience, message);
        }
        var last: ?Target = null;
        {
            self.subscriptions.lockPointers();
            defer self.subscriptions.unlockPointers();
            for (self.subscriptions.items, 0..) |subscription, index| {
                const agent = if (audience == .transcript) audience.transcript else null;
                const wanted = self.inAudience(audience, message, index) and
                    (if (agent) |id| self.receives(subscription.peer.serial, id, message) else true);
                if (wanted) self.sendBefore(gpa, &last, .{ .peer = subscription.peer, .agent = agent }, message);
            }
            if (audience == .session and (message == .surface_updated or message == .surface_removed)) {
                for (self.uis.items) |ui| {
                    if (!self.isSubscriber(ui.peer.serial)) {
                        self.sendBefore(gpa, &last, .{ .peer = ui.peer, .agent = null }, message);
                    }
                }
            }
        }
        const target = last orelse return false;
        self.sendLast(gpa, target, message);
        return true;
    }

    /// A connection that a message goes to, and the subscription it
    /// belongs to, if any.
    const Target = struct {
        peer: Peer,
        agent: ?[]const u8 = null,

        fn send(self: Target, message: protocol.Message, budget: Outbox.Budget) void {
            if (self.agent) |agent| self.peer.sendFor(agent, message, budget) else self.peer.send(message, budget);
        }
    };

    /// Whether a subscription of `serial` in `scope` selects a kept notice
    /// about `about`, or about the session when `about` is empty.
    fn selectsUnseen(self: *const Clients, serial: u32, scope: UnseenScope, about: []const []const u8) bool {
        if (about.len == 0 and scope != .subscribed) return false;
        const audience: Audience = if (about.len == 0) .session else .{ .agents = about };
        for (self.subscriptions.items) |subscription| {
            const in_scope = switch (scope) {
                .subscribed => subscription.peer.serial == serial,
                .every_agent => subscription.isFor(serial, null),
                .agent => |id| subscription.isFor(serial, id),
            };
            if (in_scope and takes(audience, .notice, subscription)) return true;
        }
        return false;
    }

    fn listed(list: []const []const u8, agent: []const u8) bool {
        for (list) |each| {
            if (std.mem.eql(u8, each, agent)) return true;
        }
        return false;
    }

    /// Sends a per-connection accept-filtered copy of a `tool_call` or `tool_result`
    /// to every matching subscriber and frees `message` once sent.
    fn sendFiltered(self: *Clients, gpa: Allocator, audience: Audience, message: protocol.Message) bool {
        var sent = false;
        {
            self.subscriptions.lockPointers();
            defer self.subscriptions.unlockPointers();
            const agent = audience.transcript;
            for (self.subscriptions.items, 0..) |subscription, index| {
                if (!self.inAudience(audience, message, index)) continue;
                sent = true;
                if (!self.receives(subscription.peer.serial, agent, message)) continue;
                const copy = self.cloneFiltered(gpa, subscription.peer, message) catch {
                    subscription.peer.lose(message);
                    continue;
                };
                subscription.peer.sendFor(agent, copy, self.budget);
            }
        }
        if (sent) message.deinit(gpa);
        return sent;
    }

    /// Removes the content and actions that `peer` does not accept from
    /// `message`. Does not change `message` when it fails.
    fn filterInPlace(
        self: *const Clients,
        gpa: Allocator,
        peer: Peer,
        message: *protocol.Message,
    ) Allocator.Error!void {
        const accept = self.acceptOf(peer.serial);
        const body: *tools.content.Body = switch (message.*) {
            .tool_call => |*call| &call.body,
            .tool_result => |*result| &result.body,
            .job_started => |*job| &job.result,
            .job_ended => |*job| &job.result,
            .display => |*shown| &shown.parts,
            .surface_updated => |*surface| &surface.parts,
            .notice => |*notice| {
                const filtered = try tools.content.negotiateBundle(gpa, notice.content, accept);
                notice.content.deinit(gpa);
                notice.content = filtered;
                return;
            },
            .user_message => |*prompt| {
                const has_body = for (prompt.payloads) |payload| {
                    if (payload == .reference and payload.reference.shown().body != null) break true;
                } else false;
                if (!has_body) return;
                const filtered = try attachments.negotiatePayloads(gpa, prompt.payloads, accept);
                attachments.deinitPayloads(gpa, prompt.payloads);
                prompt.payloads = filtered;
                return;
            },
            .actions => |*list| {
                const filtered = try actions.filterForUi(gpa, list.*, self.uiName(peer.serial), self.custom_actions);
                deep.deinit(gpa, list.*);
                list.* = filtered;
                return;
            },
            else => return,
        };
        const filtered = try offeredBody(gpa, body.*, accept, if (message.* == .surface_updated) self.offer else null);
        tools.content.deinitBody(gpa, body.*);
        body.* = filtered;
    }

    /// Copies `message` with the content and actions that `peer` accepts.
    fn cloneFiltered(
        self: *const Clients,
        gpa: Allocator,
        peer: Peer,
        message: protocol.Message,
    ) Allocator.Error!protocol.Message {
        var copy = try wire.own(protocol.Message, gpa, message);
        errdefer copy.deinit(gpa);
        try self.filterInPlace(gpa, peer, &copy);
        return copy;
    }

    /// Sends `message` to `target`, or frees it when it cannot be filtered.
    fn sendLast(self: *Clients, gpa: Allocator, target: Target, message: protocol.Message) void {
        var filtered = message;
        self.filterInPlace(gpa, target.peer, &filtered) catch {
            target.peer.lose(message);
            return filtered.deinit(gpa);
        };
        target.send(filtered, self.budget);
    }

    /// Sends a copy of `message` to `last.*` and makes `peer` the last client.
    fn sendBefore(self: *Clients, gpa: Allocator, last: *?Target, target: Target, message: protocol.Message) void {
        defer last.* = target;
        const before = last.* orelse return;
        const copy = self.cloneFiltered(gpa, before.peer, message) catch return before.peer.lose(message);
        before.send(copy, self.budget);
    }

    /// Sends `message` to the clients that get the replies of `agent` whole.
    fn sendFinished(self: *Clients, gpa: Allocator, agent: []const u8, message: protocol.Message) void {
        defer message.deinit(gpa);
        self.subscriptions.lockPointers();
        defer self.subscriptions.unlockPointers();
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (!self.getsFinished(agent, message, index)) continue;
            const copy = self.cloneFiltered(gpa, subscription.peer, message) catch {
                subscription.peer.lose(message);
                continue;
            };
            subscription.peer.sendFor(agent, copy, .exempt);
        }
    }

    /// Notes that a message of kind `tag` was lost for each client that gets
    /// the replies of `agent` whole.
    fn loseFinished(self: *Clients, agent: []const u8, tag: std.meta.Tag(protocol.Message)) void {
        for (self.subscriptions.items, 0..) |subscription, index| {
            if (self.getsFinished(agent, tag, index)) subscription.peer.lose(tag);
        }
    }

    fn getsFinished(
        self: *const Clients,
        agent: []const u8,
        tag: std.meta.Tag(protocol.Message),
        index: usize,
    ) bool {
        return self.inAudience(.{ .transcript = agent }, tag, index) and
            !self.streams(self.subscriptions.items[index].peer.serial, agent);
    }

    /// Whether a client gets the replies of `agent` whole.
    fn hasFinished(self: *const Clients, agent: []const u8) bool {
        for (self.subscriptions.items) |subscription| {
            if (subscription.covers(agent) and !self.streams(subscription.peer.serial, agent)) return true;
        }
        return false;
    }

    /// Whether a client subscribes to `agent` by its id.
    fn views(self: *const Clients, agent: []const u8) bool {
        for (self.subscriptions.items) |subscription| {
            const viewed = subscription.agent orelse continue;
            if (std.mem.eql(u8, viewed, agent)) return true;
        }
        return false;
    }

    fn hasTranscript(self: *const Clients, agent: []const u8) bool {
        for (self.subscriptions.items) |subscription| if (subscription.covers(agent)) return true;
        return false;
    }

    /// Whether the connection `serial`, which subscribes to `agent`, gets its
    /// replies as they stream.
    fn streams(self: *const Clients, serial: u32, agent: []const u8) bool {
        return self.streamOf(serial, agent) orelse true;
    }

    /// The `stream` that applies to `agent` for the connection `serial`, or
    /// null when it does not subscribe to `agent`. A subscription to every
    /// agent decides only without one to `agent`.
    fn streamOf(self: *const Clients, serial: u32, agent: []const u8) ?bool {
        var every: ?bool = null;
        for (self.subscriptions.items) |subscription| {
            if (subscription.isFor(serial, agent)) return subscription.stream;
            if (subscription.isFor(serial, null)) every = subscription.stream;
        }
        return every;
    }

    /// Whether the connection `serial`, which subscribes to `agent`, gets
    /// `message` of it with its `stream`.
    fn receives(self: *const Clients, serial: u32, agent: []const u8, message: protocol.Message) bool {
        if (self.streams(serial, agent)) return true;
        return switch (message) {
            .reply_started,
            .text_delta,
            .thinking_delta,
            .stream_discarded,
            .reply_finished,
            .tool_output,
            .tool_progress,
            => false,
            .tool_call => |call| call.parent != null,
            .tool_result => !self.dropping,
            .response,
            .replay_started,
            .replay_ended,
            .messages_dropped,
            .user_message,
            .reply,
            .tool_started,
            .notice,
            .compaction,
            .post,
            .display,
            .surface_updated,
            .surface_removed,
            .session_updated,
            .selection,
            .models,
            .usage,
            .actions,
            .attachment_providers,
            .dialog_opened,
            .dialog_closed,
            .agent_started,
            .agent_updated,
            .agent_removed,
            .job_started,
            .job_ended,
            .job_removed,
            .vars,
            .agent_vars,
            .prompts_returned,
            .ui_options,
            .restart_pending,
            .restarting,
            .action_run,
            .action_cancel,
            => true,
        };
    }

    /// Whether `message` belongs to an agent's transcript, which only its
    /// subscribers get.
    fn forAgent(tag: std.meta.Tag(protocol.Message)) bool {
        return switch (tag) {
            .replay_started,
            .replay_ended,
            .user_message,
            .reply_started,
            .text_delta,
            .thinking_delta,
            .stream_discarded,
            .reply_finished,
            .reply,
            .tool_call,
            .tool_started,
            .tool_output,
            .tool_progress,
            .tool_result,
            .post,
            .display,
            .compaction,
            .prompts_returned,
            .actions,
            .usage,
            .agent_vars,
            => true,
            .response,
            .messages_dropped,
            .notice,
            .surface_updated,
            .surface_removed,
            .session_updated,
            .selection,
            .models,
            .dialog_opened,
            .dialog_closed,
            .agent_started,
            .agent_updated,
            .agent_removed,
            .job_started,
            .job_ended,
            .job_removed,
            .vars,
            .attachment_providers,
            .ui_options,
            .restart_pending,
            .restarting,
            .action_run,
            .action_cancel,
            => false,
        };
    }

    /// Keeps returned prompts, which it owns, for the next UI.
    fn keepReturned(self: *Clients, gpa: Allocator, next: ReturnedPrompts) void {
        const old = self.returned orelse {
            self.returned = next;
            return;
        };
        self.returned = ReturnedPrompts.join(gpa, old, next) catch return next.deinit(gpa);
    }

    /// Keeps a notice, which it owns, for the next UI, in place of the
    /// oldest one when it keeps `max_unseen`.
    fn keepUnseen(self: *Clients, gpa: Allocator, notice: Notice) void {
        if (self.unseen.items.len == max_unseen) {
            (protocol.Message{ .notice = self.unseen.orderedRemove(0) }).deinit(gpa);
        }
        self.unseen.append(gpa, notice) catch (protocol.Message{ .notice = notice }).deinit(gpa);
    }
};

/// The calls that run now, oldest first. The newest one gets the actions.
const Calls = struct {
    running: std.ArrayList(Running) = .empty,
    /// The calls that have not started, and their agents.
    pending: std.ArrayList(Pending) = .empty,

    const Pending = struct {
        id: []const u8,
        /// The name of the tool.
        name: []const u8,
        agent: *Node,
        has_parent: bool = false,

        fn deinit(self: *Pending, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.name);
            self.* = undefined;
        }
    };

    const Running = struct {
        id: []const u8,
        /// The name of the tool. Empty when the call started without a `tool_call`.
        name: []const u8,
        started_ms: i64,
        actions: []const actions.Available,
        /// The agent that makes the call.
        agent: *Node,
        has_parent: bool = false,
        /// The end of the call's output, for a replay.
        output: std.ArrayList(u8) = .empty,

        fn deinit(self: *Running, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.name);
            deep.deinit(gpa, self.actions);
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
        for (self.pending.items) |*pending| pending.deinit(gpa);
        self.pending.clearRetainingCapacity();
    }

    const DropScope = enum { foreground, all };

    fn endTurn(self: *Calls, gpa: Allocator, agent: *const Node) void {
        self.dropFor(gpa, agent, .foreground);
    }

    fn dropAll(self: *Calls, gpa: Allocator, agent: *const Node) void {
        self.dropFor(gpa, agent, .all);
    }

    fn dropFor(self: *Calls, gpa: Allocator, agent: *const Node, scope: DropScope) void {
        var at: usize = 0;
        while (at < self.running.items.len) {
            const entry = self.running.items[at];
            if (entry.agent != agent or (scope == .foreground and entry.has_parent)) {
                at += 1;
                continue;
            }
            var call = self.running.orderedRemove(at);
            call.deinit(gpa);
        }
        at = 0;
        while (at < self.pending.items.len) {
            const entry = self.pending.items[at];
            if (entry.agent != agent or (scope == .foreground and entry.has_parent)) {
                at += 1;
                continue;
            }
            var pending = self.pending.swapRemove(at);
            pending.deinit(gpa);
        }
    }

    /// The running call `call_id` of `agent`.
    fn find(self: *const Calls, agent: *const Node, call_id: []const u8) ?Running {
        for (self.running.items) |entry| {
            if (entry.agent == agent and std.mem.eql(u8, entry.id, call_id)) return entry;
        }
        return null;
    }

    /// Adds `call` of `agent` to the calls that have not started.
    fn addPending(
        self: *Calls,
        gpa: Allocator,
        call: @FieldType(protocol.Message, "tool_call"),
        agent: *Node,
    ) void {
        const copy = gpa.dupe(u8, call.call_id) catch return;
        const name = gpa.dupe(u8, call.name) catch {
            gpa.free(copy);
            return;
        };
        self.pending.append(gpa, .{
            .id = copy,
            .name = name,
            .agent = agent,
            .has_parent = call.parent != null,
        }) catch {
            gpa.free(copy);
            gpa.free(name);
        };
    }

    /// Records the start of a call. A call that is not pending is the call of `fallback`.
    fn start(
        self: *Calls,
        gpa: Allocator,
        started: @FieldType(protocol.Message, "tool_started"),
        fallback: *Node,
    ) Allocator.Error!*Node {
        const id = try gpa.dupe(u8, started.call_id);
        errdefer gpa.free(id);
        const list = try deep.dupe(gpa, started.actions);
        errdefer deep.deinit(gpa, list);
        var agent: *Node = fallback;
        var name: []const u8 = "";
        var has_parent = false;
        errdefer gpa.free(name);
        for (self.pending.items, 0..) |pending, at| {
            if (!std.mem.eql(u8, pending.id, id)) continue;
            const found = self.pending.swapRemove(at);
            gpa.free(found.id);
            agent = found.agent;
            name = found.name;
            has_parent = found.has_parent;
            break;
        }
        try self.running.append(gpa, .{
            .id = id,
            .name = name,
            .started_ms = started.started_ms,
            .actions = list,
            .agent = agent,
            .has_parent = has_parent,
        });
        return agent;
    }

    fn show(self: *Calls, gpa: Allocator, id: []const u8, text: []const u8) void {
        const at = self.index(id) orelse return;
        const call = &self.running.items[at];
        // ziglint-ignore: Z026
        call.show(gpa, text) catch {};
    }

    /// Drops the call `id`. Returns the owning agent when it was running.
    fn end(self: *Calls, gpa: Allocator, id: []const u8) ?*Node {
        if (self.index(id)) |at| {
            var call = self.running.orderedRemove(at);
            const agent = call.agent;
            call.deinit(gpa);
            return agent;
        }
        for (self.pending.items, 0..) |pending, at| {
            if (!std.mem.eql(u8, pending.id, id)) continue;
            var found = self.pending.swapRemove(at);
            found.deinit(gpa);
            break;
        }
        return null;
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

const PendingEvent = struct {
    post: Core.Post,
    /// Whether a job's completion raised it.
    job: bool = false,
    /// Whether this input may start a turn on an idle agent.
    run_if_idle: bool = true,
    /// When the post arrived, in Unix milliseconds.
    time: i64 = 0,
    /// Identifies the post for clients while it waits.
    ref: u32,
    /// Whether clients have its content, as a queued message.
    announced: bool = false,
    /// Its entry when it was recorded before the agent took it.
    recorded: ?u32 = null,

    fn deinit(self: PendingEvent, gpa: Allocator) void {
        self.post.deinit(gpa);
    }
};

/// A prompt in an agent's queue.
const Queued = struct {
    /// Identifies the prompt for clients while it waits.
    ref: u32,
    prompt: provider.Prompt,
    /// Whether clients have its content, as a queued message.
    announced: bool = false,
};

/// Prompts that left an agent's queue.
const Taken = struct {
    buffer: [Core.max_queued]Queued = undefined,
    len: usize = 0,
    /// When they were taken, in Unix milliseconds.
    time: i64 = 0,

    fn items(self: *const Taken) []const Queued {
        return self.buffer[0..self.len];
    }

    fn free(self: *const Taken, gpa: Allocator) void {
        for (self.items()) |queued| queued.prompt.deinit(gpa);
    }
};

/// One agent of the tree: its session, lifecycle state machine, and display state.
pub const Node = struct {
    loop: *Loop,
    /// Owned by the loop except while borrowed by a worker task.
    session: Borrowed(*Session),
    /// Its id, as `Session.id` holds it.
    id: []const u8,
    /// Its number in the tree. The root is 0.
    number: u32 = 0,
    /// The wire id of the call that started it. Empty for the root.
    call_id: []const u8 = "",
    /// The name of its definition.
    name: []const u8 = "",
    /// Its title, for the user. Owned by `core.gpa`.
    title: []u8 = &.{},
    /// Its working directory. Owned by `core.gpa`.
    cwd: []u8 = &.{},
    /// Ends its turn.
    abort: *Latch,
    /// Per-call stop and detach controls for its running batch.
    call_controls: *Session.CallControls,
    /// Events for its model. They go into the history before its next request.
    events: std.ArrayList(PendingEvent) = .empty,
    /// Prompts for its next request.
    queued: std.ArrayList(Queued) = .empty,
    return_to: ?u32 = null,
    hook_prompts: Core.Prompts = .{},
    turn_started_ms: ?i64 = null,
    active_ms: i64 = 0,
    calls: u32 = 0,
    compacting: bool = false,
    /// Whether it started a turn in this core.
    started: bool = false,
    /// Whether this agent should resume after a restart exec.
    resume_on_restart: bool = false,
    /// Whether jobs of this agent are being resumed on startup.
    resuming_jobs: bool = false,
    activity_text: ?[]const u8 = null,
    retry: ?protocol.Retry = null,
    /// The activity that its last `activity` reported.
    reported: ?Reported = null,
    /// Whether it was last seen busy.
    state: State = .idle,
    /// How and when its last turn in this core ended. Null before then.
    ended: ?Ended = null,
    /// Whether the agent was quiescent when the actions were last published.
    quiescent: bool = true,
    /// The first error of its current or last turn.
    failure: ?[]const u8 = null,
    /// The actions that its subscribers last got.
    published: []actions.Available = &.{},
    /// Its reply so far, for a replay.
    streaming: Streaming = .{},
    /// Its history, for a replay. Null for the root, whose journal
    /// changes with the session.
    journal: ?*Journal = null,
    /// Shared write-disabled flag on `session`, checked by the loop when writing journal records directly.
    unrecorded: *std.atomic.Value(bool),
    /// Awake timestamp when this agent becomes eligible for idle compression, or 0 when unarmed.
    idle_compress_due_ns: i96 = 0,
    /// Display and usage records emitted while a worker holds `session`, flushed on `restore`.
    pending_records: std.ArrayList(PendingRecord) = .empty,
    /// Pending interrupt kind set while a worker holds `session`, or null.
    pending_interrupt: ?Turn.Interrupt = null,
    /// Optional custom reason for a stop interrupt, owned by `core.gpa`.
    stop_reason: ?[]const u8 = null,
    /// The reply of the agent's current work while a caller waits for it.
    /// The loop holds a reference.
    reply: ?*Core.Reply = null,
    /// Job ids waiting for this agent's current work to become quiescent.
    wait_jobs: std.ArrayList(u32) = .empty,
    /// True when this agent's derived wait-job progress needs flushing.
    wait_progress_dirty: bool = false,
    /// Last observed running background job count for this agent.
    running_jobs: usize = 0,
    /// Its current period of work, or the last one while it is quiescent.
    work: Work = .{},
    lifetime: Session.Lifetime = .session,
    hidden: bool = false,
    /// Whether the caller that spawned it did not release it yet.
    held: bool = false,
    /// Tasks that run its `agent_quiescent` hooks.
    quiescent_hooks: u32 = 0,

    const State = enum { idle, running };

    /// The time from when an agent becomes busy until it is quiescent.
    const Work = struct {
        active: bool = false,
        /// Steps started. The first is 1.
        step: u32 = 0,
        /// Awake timestamp of its time limit.
        due_ns: ?i96 = null,
        /// What the agent and the agents below it had spent when it began.
        spent_before: f64 = 0,
        /// Its cost limit in USD.
        max_cost: ?f64 = null,
        /// The limit that the next step would pass.
        reached: ?agents.WorkLimits.Kind = null,
        /// The limit that ended it.
        limit: ?agents.WorkLimits.Kind = null,
    };

    const Ended = struct { reason: protocol.AgentState.Ended.Reason, time: i64 };

    /// Its state machine.
    fn machine(self: *const Node) *const Agent {
        return self.loop.tree.agent(self.number);
    }

    /// Whether its turn, hooks, or manual compaction is active.
    fn isActive(self: *const Node) bool {
        return self.machine().busy() or self.machine().compacting;
    }

    fn flushRecords(self: *Node) void {
        const session = switch (self.session.state) {
            .owned => |s| s,
            .borrowed => return,
        };
        const gpa = self.loop.core.gpa;
        for (self.pending_records.items) |disp| {
            switch (disp.kind) {
                .surface => |surf| session.recordSurface(
                    surf.id,
                    surf.agent,
                    surf.title,
                    surf.parts,
                    surf.data,
                    surf.data_file,
                    surf.actions,
                    disp.time,
                ),
                .surface_remove => |id| session.recordSurfaceRemove(id, disp.time),
                .usage => |used| session.recordAuxiliaryUsage(used),
            }
            disp.deinit(gpa);
        }
        self.pending_records.clearRetainingCapacity();
    }

    fn clearRecords(self: *Node, gpa: Allocator) void {
        for (self.pending_records.items) |disp| disp.deinit(gpa);
        self.pending_records.deinit(gpa);
    }

    fn currentTurnConst(self: *const Node) ?*const Turn {
        return switch (self.machine().state) {
            .running => |*run| run,
            else => null,
        };
    }

    /// A node for `session` below `parent`, with no title or cwd yet.
    fn init(loop: *Loop, session: *Session) Node {
        return .{
            .loop = loop,
            .session = .init(session),
            .id = session.id,
            .number = session.number,
            .call_id = session.call_id,
            .name = if (session.agent) |definition| definition.name else agents.default.name,
            .abort = &session.abort,
            .call_controls = &session.call_controls,
            .journal = if (session.number == 0) null else session.journal,
            .unrecorded = &session.unrecorded,
            .active_ms = session.last_active_ms,
            .lifetime = session.lifetime,
            .hidden = session.hidden,
        };
    }

    fn journalRecorder(self: *const Node) ?*Journal {
        if (self.unrecorded.load(.acquire)) return null;
        return if (self.parent() == null) self.loop.core.root.journal else self.journal;
    }

    /// The agent that started it. Null for the root.
    fn parent(self: *const Node) ?*Node {
        const tree = &self.loop.tree;
        const above = tree.parent(self.number) orelse return null;
        return tree.node(above);
    }

    fn describe(self: *const Node) protocol.Agent {
        return self.describeBelow(self.parent());
    }

    /// Its description as an agent below `above`.
    fn describeBelow(self: *const Node, above: ?*const Node) protocol.Agent {
        var agent: protocol.Agent = .{
            .id = self.id,
            .parent = if (above) |each| each.id else "",
            .call_id = self.call_id,
            .name = self.name,
            .title = self.title,
            .cwd = self.cwd,
            .hidden = self.hidden,
        };
        const core = self.loop.core;
        const selected = core.selectionWith(self.id) orelse return agent;
        const index = selected.model orelse return agent;
        agent.model = core.status.inner.full_names[index];
        agent.level = if (models.reasons(&core.status.inner.models[index])) selected.level else null;
        return agent;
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
    /// The time of the reply's `reply_started`.
    time: ?i64 = null,
    /// Whether `reply_finished` is still to be sent.
    open: bool = false,
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// `tool_call` messages with optional live progress for streaming calls.
    calls: std.ArrayList(CallEntry) = .empty,
    /// Set when keeping part of the reply ran out of memory, so `sendReply`
    /// reports it lost to non-streaming subscribers after the journal persists
    /// the reply.
    lost: bool = false,

    const CallEntry = struct {
        message: protocol.Message,
        progress: ?[]u8 = null,

        fn deinit(self: *CallEntry, gpa: Allocator) void {
            self.message.deinit(gpa);
            if (self.progress) |text| gpa.free(text);
            self.* = undefined;
        }
    };

    fn clear(self: *Streaming, gpa: Allocator) void {
        assert(!self.open);
        self.time = null;
        self.thinking.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        for (self.calls.items) |*entry| entry.deinit(gpa);
        self.calls.clearRetainingCapacity();
        self.lost = false;
    }

    fn deinit(self: *Streaming, gpa: Allocator) void {
        self.open = false;
        self.clear(gpa);
        self.thinking.deinit(gpa);
        self.text.deinit(gpa);
        self.calls.deinit(gpa);
        self.* = undefined;
    }
};

const PendingRecord = struct {
    time: i64,
    kind: Kind,

    const Kind = union(enum) {
        surface: SurfaceMeta,
        surface_remove: []const u8,
        usage: Core.AuxiliaryUsage,
    };

    const SurfaceMeta = struct {
        id: []const u8,
        agent: []const u8,
        title: []const u8,
        parts: []const Journal.Display.Part,
        data: []const u8 = "",
        data_file: []const u8 = "",
        actions: []const []const u8 = &.{},
    };

    fn deinit(self: PendingRecord, gpa: Allocator) void {
        switch (self.kind) {
            .surface => |surf| deep.deinit(gpa, surf),
            .surface_remove => |id| gpa.free(id),
            .usage => |used| used.deinit(gpa),
        }
    }
};

pub const Returned = struct { agent: *Node, session: Borrowed(*Session).Ref };

/// A message from the session of `agent`, which a worker holds.
pub const AgentMessage = struct { agent: *Node, message: protocol.Message };

/// A worker's answer to one of the returned session's jobs.
pub const Answer = struct { returned: Returned, event: Turn.Event };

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

    fn idle(self: *const Workers) bool {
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

    /// `dialog` is a copy for each new subscriber.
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

    /// Whether the agent `id` waits for an open dialog.
    fn findForAgent(self: *const Dialogs, id: []const u8) ?dialogs.Dialog {
        const bare = protocol.bareId(id);
        for (self.open.items) |open| {
            const asker = open.dialog.agent;
            if (asker.len > 0 and std.mem.eql(u8, protocol.bareId(asker), bare)) return open.dialog;
        }
        return null;
    }

    fn holds(self: *const Dialogs, id: []const u8) bool {
        return self.findForAgent(id) != null;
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
    var buffer: [Core.max_queued]Queued = undefined;
    var self: Loop = .{ .core = core };
    var root_agent: Node = .init(&self, root);
    root_agent.title = core.gpa.dupe(u8, root.title) catch &.{};
    root_agent.cwd = core.gpa.dupe(u8, root.place.cwd) catch &.{};
    root_agent.queued = .initBuffer(&buffer);
    defer core.gpa.free(root_agent.title);
    defer core.gpa.free(root_agent.cwd);
    root.out = root_agent.directSink();
    self.tree = .init(&root_agent, core.retry.max_retries);
    defer self.tree.deinit(core.gpa);
    const hooked = self.holdForSessionStart();
    self.restoreAll();
    self.started_ms = self.clock();
    for (core.startup_events) |event| {
        const copy = wire.own(Notice, core.gpa, event) catch {
            self.lose(self.rootAgent(), .notice);
            continue;
        };
        self.send(.{ .notice = copy });
    }
    defer root_agent.streaming.deinit(core.gpa);
    defer root_agent.clearRecords(core.gpa);
    defer self.open_dialogs.deinit(core.gpa);
    defer {
        for (self.open_actions.items) |open| core.gpa.free(open.ui);
        self.open_actions.deinit(core.gpa);
    }
    self.flushSurfaces();
    defer self.restarting_marks.deinit(core.gpa);
    defer {
        for (self.surface_view_dirty.items) |id| core.gpa.free(id);
        self.surface_view_dirty.deinit(core.gpa);
    }
    defer {
        self.clients.custom_actions = &.{};
        deep.deinit(core.gpa, self.custom_actions);
    }
    defer deep.deinit(core.gpa, root_agent.published);
    defer deep.deinit(core.gpa, self.attachment_providers);
    defer self.requested.deinit(core.gpa);
    self.reloadContent();
    _ = self.refreshCustomActions();
    _ = self.refreshAttachmentProviders();
    self.publish();
    self.syncAllIdleCompress();
    if (hooked) self.runSessionStartHooks(if (core.resumed) .@"resume" else .new);
    while (self.shouldContinue()) {
        self.stopAtReachedLimits();
        self.unloadQuiescent();
        self.removeEphemeral();
        self.maybeReclaimReload();
        self.syncIdleLimit();
        const queues = .{ .requests = &core.inbox, .events = &core.events };
        const taken = core.doorbell.select(core.io, queues) catch |err| switch (err) {
            error.Canceled => unreachable,
        };
        const next = switch (taken) {
            .requests => |incoming| {
                self.handle(incoming);
                if (self.wait_progress_dirty) self.flushWaitProgress();
                if (self.restart_pending) self.tryPendingRestart();
                continue;
            },
            .events => |event| event,
        };
        switch (next) {
            .message => |message| {
                self.observe(self.rootAgent(), message);
                const jobs_changed = message == .job_started or message == .job_ended;
                if (message == .job_ended) {
                    if (parseTreeNumber(core.id, message.job_ended.id)) |jid| self.removeWaitJob(jid);
                }
                self.send(message);
                if (jobs_changed) self.showStates();
            },
            .agent_message => |tagged| {
                self.received(tagged.agent, tagged.message);
            },
            .posted => |posted| {
                defer core.gpa.free(posted.agent);
                const target = self.agentWith(posted.agent) orelse {
                    posted.message.deinit(core.gpa);
                    continue;
                };
                self.received(target, posted.message);
            },
            .auxiliary_usage => |used| {
                const target = self.agentWith(used.agent) orelse {
                    used.deinit(core.gpa);
                    continue;
                };
                self.recordUsage(target, used);
            },
            .tool_call => |call| self.recordToolCall(call),
            .tool_result => |result| self.recordToolResult(result),
            .call_finished => |finished| self.callFinished(finished),
            .display => |disp| self.recordDisplay(disp),
            .render_progress => |task| self.dispatchRenderProgress(task),
            .jobs_resumed => {
                self.workers.ended();
                self.finishResumingJobs();
            },
            .progress_rendered => |maybe_posted| {
                self.workers.ended();
                const posted = maybe_posted orelse continue;
                defer core.gpa.free(posted.agent);
                const target = self.agentWith(posted.agent) orelse {
                    posted.message.deinit(core.gpa);
                    continue;
                };
                self.received(target, posted.message);
            },
            .reload_ready => |ready| {
                self.workers.ended();
                self.finishReload(ready);
            },
            .ui_reloaded => |reloaded| {
                defer reloaded.deinit(core.gpa);
                self.workers.ended();
                self.finishUiReload(reloaded);
            },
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
                if (!member.machine().interrupted and !self.tree.stopping and member.pending_interrupt != .stop) {
                    member.abort.reset();
                }
                member.hook_prompts = ending.prompts;
                self.advanceAgent(member, .{ .hooks_ran = .{ .before_end = @intCast(ending.prompts.len) } });
                for (member.hook_prompts.items()) |prompt| prompt.deinit(core.gpa);
                member.hook_prompts.len = 0;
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
            .send => |sending| self.deliverMessage(sending),
            .operate => |operation| self.operate(operation),
            .end => {
                self.ending = true;
                self.stop();
            },
            .action_ended => |ended| {
                if (ended.from_worker) self.workers.ended() else self.functions -= 1;
                if (ended.kind == .complete) {
                    assert(self.complete_workers > 0);
                    self.complete_workers -= 1;
                }
                if (ended.reply) |reply| {
                    switch (ended.outcome) {
                        .ok => |json| switch (ended.kind) {
                            .run, .complete => self.answer(reply, .{ .action_run = .{ .text = json } }),
                            .options => {
                                defer if (json.len > 0) core.gpa.free(json);
                                if (parseActionOptions(core.gpa, json)) |parsed| {
                                    self.answer(reply, .{ .action_options = parsed });
                                } else |err| {
                                    self.failMessage(reply, .action_failed, @errorName(err));
                                }
                            },
                        },
                        .err => |msg| {
                            defer if (msg.len > 0) core.gpa.free(msg);
                            self.failMessage(reply, .action_failed, msg);
                        },
                    }
                } else {
                    ended.outcome.deinit(core.gpa);
                }
                self.publish();
            },
            .prepare_prompt_done => |done| {
                self.workers.ended();
                assert(self.prepare_workers > 0);
                self.prepare_workers -= 1;
                if (done.had_audio) {
                    assert(self.transcribe_workers > 0);
                    self.transcribe_workers -= 1;
                }
                defer core.gpa.free(done.agent);
                switch (done.outcome) {
                    .ok => |prompt| {
                        const agent = self.agentWith(done.agent) orelse {
                            prompt.deinit(core.gpa);
                            self.fail(done.reply, .unknown_agent);
                            continue;
                        };
                        self.submit(done.reply, agent, prompt, done.interrupt);
                    },
                    .err => |failure| {
                        defer if (failure.message.len > 0) core.gpa.free(failure.message);
                        self.failMessage(done.reply, failure.code, failure.message);
                    },
                }
            },
            .search_done => |done| {
                self.workers.ended();
                assert(self.search_workers > 0);
                self.search_workers -= 1;
                self.respond(done.reply, done.outcome);
            },
            .replay_done => |task| self.finishReplay(task),
            .delivered => self.deliveries -= 1,
            .moved => |id| {
                defer core.gpa.free(id);
                if (self.agentWith(id)) |agent| {
                    self.syncCwd(agent);
                    self.syncIdleCompress(agent);
                }
            },
            .worked => {
                self.workers.ended();
                const moved = self.moving.?;
                self.moving = null;
                _ = ensureFreshPlace(moved);
                self.wakeHeld();
            },
            .surface_view_done => {
                self.workers.ended();
                self.surface_view_busy = false;
                self.pumpSurfaceViewHooks();
            },
            .release_agent => |id| {
                defer core.gpa.free(id);
                if (self.agentWith(id)) |agent| agent.held = false;
            },
            .quiescent_hooks_ran => |agent| {
                agent.quiescent_hooks -= 1;
                self.quiescent_workers.ended();
                if (self.quiescent_workers.idle()) self.disarmQuiescentGrace();
            },
            .quiescent_grace_expired => |generation| {
                if (generation == self.quiescent_grace.generation) {
                    self.clearQuiescentGrace();
                    if (!self.quiescent_workers.idle()) self.quiescent_abort.set(core.io);
                }
            },
            .work_time_expired => |generation| if (generation == self.work_timer.generation) self.stopOverdue(),
            .stale => |serial| self.recover(serial),
            .marked => |serial| if (self.removeRestartMark(serial) and self.restarting_marks.items.len == 0) {
                self.restarting_requester = null;
                self.restart();
                self.wakeHeld();
            },
            .disconnected => |closed| {
                // Requests that the connection sent before it closed wait in
                // another queue.
                while (core.inbox.take(core.io)) |incoming| self.handle(incoming);
                self.drop(closed.serial);
                closed.forgotten.set(core.io);
            },
            .wake => |given| self.deliverWake(given),
            .stop_agent => |id| {
                defer core.gpa.free(id);
                if (self.agentWith(id)) |agent| self.stopAgent(agent);
            },
            .chosen => |agent| {
                defer core.gpa.free(agent);
                const selected: ?Core.Selection = selected: {
                    const status_guard = core.status.lock(core.io);
                    defer status_guard.unlock(core.io);
                    break :selected (status_guard.value.sessionWith(&core.root, agent) orelse break :selected null)
                        .selection;
                };
                if (std.mem.eql(u8, agent, core.id)) self.disarmCacheWarm();
                if (selected) |now| self.announce(agent, now);
                self.checkModelAgain();
                self.wakeHeld();
            },
            .titled => |agent_id| {
                defer core.gpa.free(agent_id);
                if (self.agentWith(agent_id)) |agent| {
                    self.syncTitle(agent);
                    self.syncIdleCompress(agent);
                }
            },
            .actions_changed => {
                if (self.refreshCustomActions()) self.publishForced();
            },
            .job_safe_wait => self.maybeSignalRestartYield(),
            .published => if (core.currentVars()) |vars| {
                self.flushVars(self.rootAgent());
                self.syncIdleCompress(self.rootAgent());
                if (vars.changes(core.gpa) catch null) |text| self.send(.{ .vars = .{ .text = text } });
            },
            .agent_published => |agent_id| {
                defer core.gpa.free(agent_id);
                if (self.agentWith(agent_id)) |agent| {
                    self.syncVars(agent);
                    self.syncIdleCompress(agent);
                }
            },
            .history_released => self.unload_pending = true,
            .surfaces_changed => {
                self.flushSurfaces();
                self.syncIdleCompress(self.rootAgent());
            },
            .content_ready => |job| {
                self.requested.finish(core, job);
                self.answerContent(job);
                self.startContent();
            },
            .resume_turn => |resume_root| {
                if (!self.tree.stopping) {
                    const head = self.rootAgent();
                    if (resume_root and !self.selectionOf(head).isNone() and shouldResumeAgent(head)) {
                        self.advanceAgent(head, .{ .resume_turn = true });
                    }
                    self.tree.lockPointers();
                    defer self.tree.unlockPointers();
                    var all = self.tree.iterateChildren();
                    while (all.next()) |agent| {
                        if (!agent.machine().resume_pending) continue;
                        const run = !self.selectionOf(agent).isNone() and self.load(agent) and shouldResumeAgent(agent);
                        self.advanceAgent(agent, .{ .resume_turn = run });
                    }
                    all = self.tree.iterateChildren();
                    while (all.next()) |agent| {
                        if (agent.machine().quiescent()) self.finishWork(agent);
                    }
                }
            },
            .session_start_ran => {
                self.workers.ended();
                self.endSessionStart();
            },
            .activity => |set| {
                defer core.gpa.free(set.agent);
                const shown = self.agentWith(set.agent);
                if (shown != null and shown.?.isActive() and set.text.len > 0) {
                    self.setActivityText(shown.?, set.text);
                } else {
                    if (shown) |agent| self.setActivityText(agent, null);
                    core.gpa.free(set.text);
                }
            },
            .retry => |set| {
                defer core.gpa.free(set.agent);
                const shown = self.agentWith(set.agent);
                if (shown != null and shown.?.isActive()) {
                    self.setRetry(shown.?, set.retry);
                } else {
                    if (shown) |agent| self.setRetry(agent, null);
                    if (set.retry) |retry| retry.deinit(core.gpa);
                }
            },
            .compacting => |set| {
                defer core.gpa.free(set.agent);
                if (self.agentWith(set.agent)) |agent| {
                    agent.compacting = set.now;
                    self.showActivity(agent);
                    self.markWaitProgress(agent);
                }
            },
            .models => |list| {
                self.replaceModels(list.entries, list.full_names, list.fallback);
                self.checkModelAgain();
            },
            .catalog => |state| {
                self.catalog = state;
                self.tree.lockPointers();
                defer self.tree.unlockPointers();
                var all = self.tree.iterate();
                while (all.next()) |agent| self.showActivity(agent);
            },
            .inspect => |seen| self.inspect(seen),
            .list_agents => |snap| self.listAgents(snap),
            .trigger => |asked| {
                defer core.gpa.free(asked.agent);
                defer core.gpa.free(asked.name);
                defer core.gpa.free(asked.call_id);
                const target = self.agentWith(asked.agent) orelse continue;
                _ = self.runNamedAction(target, .core, asked.name, asked.call_id, "", null);
            },
            .ui_action => |req| {
                defer core.gpa.free(req.targets);
                defer core.gpa.free(req.ui);
                defer core.gpa.free(req.name);
                defer core.gpa.free(req.args);
                for (req.targets) |serial| {
                    self.dispatchUiAction(req.call, serial, req.ui, req.name, req.args, req.handler);
                }
            },
            .ui_action_cancel => |call| self.cancelUiAction(call),
            .compact => |asked| {
                defer core.gpa.free(asked.agent);
                defer core.gpa.free(asked.instructions);
                const target = self.agentWith(asked.agent) orelse continue;
                if (target.isActive() or target.session.isBorrowed() or self.tree.stopping) continue;
                if (!self.selectionUsable(target)) continue;
                _ = self.startCompactWith(target, asked.instructions);
            },
            .dialog_opened => |open| self.openDialog(open.dialog, open.handler),
            .dialog_closed => |id| if (self.open_dialogs.index(id)) |index| {
                _ = self.closeDialog(index);
                self.send(.{ .dialog_closed = id });
            },
            .jobs_changed => self.showStates(),
            .warm_fired => |fired| self.onWarmFired(fired.generation, fired.canceled),
            .warm_pinged => |pinged| {
                defer pinged.deinit(core.gpa);
                self.onWarmPinged(pinged);
            },
            .idle_compress_fired => |fired| self.onIdleCompressFired(fired.generation),
            .idle_limit_passed => |generation| self.onIdleLimitPassed(generation),
        }
        if (self.wait_progress_dirty) self.flushWaitProgress();
        if (self.restart_pending) self.tryPendingRestart();
    }
    while (self.requested.takeWaiter(core.gpa, null)) |waiter| switch (waiter.task) {
        .block => self.failMessage(waiter.reply, .action_failed, "jig is stopping"),
        .content => self.fail(waiter.reply, .busy),
    };
    self.disarmCacheWarm();
    self.disarmIdleCompress();
    self.disarmWorkTimer();
    self.disarmIdleLimit();
    self.disarmQuiescentGrace();
    self.warm_workers.await(core.io);
    self.idle_group.cancel(core.io);
    self.workers.await(core.io);
    self.quiescent_workers.await(core.io);
    self.flushAllVars();
    self.saveAllUsage();
    self.flushSurfaces();
    assert(!self.anyRuns());
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        agent.wait_jobs.clearRetainingCapacity();
        if (agent.reply) |reply| {
            agent.reply = null;
            reply.resolve(.stopped, "", "", .{});
            reply.release();
        }
    }
    all = self.tree.iterateChildren();
    while (all.next()) |child| self.freeChild(child);
    self.calls.deinit(core.gpa);
    for (root_agent.events.items) |event| event.deinit(core.gpa);
    root_agent.events.deinit(core.gpa);
    root_agent.wait_jobs.deinit(core.gpa);
    for (root_agent.hook_prompts.items()) |prompt| prompt.deinit(core.gpa);
    if (root_agent.activity_text) |text| core.gpa.free(text);
    if (root_agent.failure) |text| core.gpa.free(text);
    if (root_agent.stop_reason) |reason| core.gpa.free(reason);
    if (root_agent.retry) |retry| retry.deinit(core.gpa);
    self.clients.deinit(core.gpa);
}

/// Whether the loop takes more events. It ends once the work that it
/// waits for ended.
fn shouldContinue(self: *Loop) bool {
    if (!self.ending) return true;
    self.failUiActions(true);
    if (self.warmer.cancel != null) self.disarmCacheWarm();
    if (self.idle_timer.cancel != null) self.disarmIdleCompress();
    if (self.work_timer.cancel != null) self.disarmWorkTimer();
    self.disarmIdleLimit();
    if (!self.quiescent_workers.idle()) self.armQuiescentGrace();
    if (self.anyRuns() or self.functions > 0 or self.deliveries > 0 or
        !self.workers.idle() or !self.warm_workers.idle() or !self.quiescent_workers.idle())
    {
        return true;
    }
    self.clients.close(self.core.gpa);
    self.syncAttachedUis();
    return false;
}

fn drop(self: *Loop, serial: u32) void {
    const had_owner_or_ui = self.hasOwnerOrUi();
    if (self.core.owner.load(.acquire) == serial) self.core.owner.store(Core.no_owner, .release);
    self.clients.drop(self.core.gpa, serial);
    while (self.requested.takeWaiter(self.core.gpa, serial)) |_| {}
    self.clearClientSurfaceViews(serial);
    if (self.clients.uis.items.len == 0) self.disarmCacheWarm();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.return_to == serial) agent.return_to = null;
    }
    self.syncAttachedUis();
    if ((had_owner_or_ui or self.clients.connections.items.len == 0) and !self.hasOwnerOrUi()) self.endIfAlone();
    if (self.removeRestartMark(serial)) {
        if (self.restarting_requester == serial or self.tree.stopping) {
            self.restarting_marks.clearRetainingCapacity();
            self.restarting_requester = null;
            self.core.restart.?.cancel(self.core.restart.?.ctx);
            self.clearRestartState();
        } else if (self.restarting_marks.items.len == 0) {
            self.restarting_requester = null;
            self.restart();
            self.wakeHeld();
        }
    }
}

fn isRestarting(self: *const Loop) bool {
    return self.restarting_marks.items.len > 0;
}

fn removeRestartMark(self: *Loop, serial: u32) bool {
    for (self.restarting_marks.items, 0..) |marked, idx| {
        if (marked == serial) {
            _ = self.restarting_marks.swapRemove(idx);
            return true;
        }
    }
    return false;
}

/// Reports dropped messages to the client `serial`, then sends it the
/// current state.
fn recover(self: *Loop, serial: u32) void {
    const index = self.clients.uiIndex(serial) orelse return self.recoverSubscriber(serial);
    const ui = self.clients.uis.items[index].peer;
    const before = self.clients.focus(ui, null, self.clients.selected(serial, null));
    defer self.clients.unfocus(before);
    self.send(.messages_dropped);
    self.sendAgents();
    self.sendSurfaces();
    self.greet(ui);
    self.sendSession();
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| self.lose(self.rootAgent(), .models);
    self.announce(self.core.id, self.selection());
    if (self.core.currentVars()) |vars| if (vars.snapshot(self.core.gpa)) |all| {
        if (all.len > 0) self.send(.{ .vars = .{ .text = all } }) else self.core.gpa.free(all);
    } else |_| self.lose(self.rootAgent(), .vars);
    if (deep.dupe(self.core.gpa, self.attachment_providers)) |list| {
        self.send(.{ .attachment_providers = list });
    } else |_| self.lose(self.rootAgent(), .actions);
}

fn recoverSubscriber(self: *Loop, serial: u32) void {
    const peer = for (self.clients.subscriptions.items) |subscription| {
        if (subscription.peer.serial == serial) break subscription.peer;
    } else return;
    peer.send(.messages_dropped, .exempt);
    self.welcome(peer, self.clients.selected(serial, null));
    self.catchUpAll(peer);
}

/// A copy of the turn state of the agent `agent`, for tests.
pub const Inspect = struct {
    agent: []const u8,
    running: bool = false,
    started: bool = false,
    waiting_model: bool = false,
    quiescent: bool = true,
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
    seen.started = agent.turn_started_ms != null;
    seen.quiescent = agent.machine().quiescent();
    seen.waiting_model = if (agent.currentTurnConst()) |run| run.state == .waiting_model else false;
    const text = agent.streaming.text.items;
    seen.text_len = @min(text.len, seen.text.len);
    @memcpy(seen.text[0..seen.text_len], text[0..seen.text_len]);
}

fn listAgents(self: *Loop, snap: *Core.AgentsSnapshot) void {
    defer snap.done.set(self.core.io);
    snap.items = self.agentSummaries(snap.arena) catch {
        snap.oom = true;
        return;
    };
}

fn agentSummaries(self: *Loop, arena: Allocator) Allocator.Error![]const tools.lua.AgentSummary {
    var items: std.ArrayList(tools.lua.AgentSummary) = .empty;
    var all = self.tree.iterate();
    while (all.next()) |node| {
        const meta = try self.core.agentMetadata(arena, node.id);
        try items.append(arena, .{
            .id = try arena.dupe(u8, node.id),
            .parent = if (node.parent()) |parent| try arena.dupe(u8, parent.id) else null,
            .name = try arena.dupe(u8, if (node.name.len > 0) node.name else "default"),
            .title = try arena.dupe(u8, node.title),
            .state = if (node.isActive())
                "running"
            else if (node.machine().quiescent())
                "quiescent"
            else
                "idle",
            .model = if (meta) |m| m.model else null,
            .thinking = if (meta) |m| m.thinking else null,
            .cwd = try arena.dupe(u8, node.cwd),
            .running_jobs = @intCast(self.core.jobs.runningFor(node.id)),
        });
    }
    return items.items;
}

/// Whether any agent runs or compacts.
fn anyRuns(self: *const Loop) bool {
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.isActive()) return true;
    }
    return false;
}

fn dispatchRenderProgress(self: *Loop, task: Core.RenderProgress) void {
    const core = self.core;
    self.workers.start(core.io, Core.renderProgressWorker, .{ core, task }) catch {
        defer task.deinit(core.gpa);
        const target = self.agentWith(task.agent) orelse return;
        const cid = core.gpa.dupe(u8, task.call_id) catch return self.lose(target, .tool_progress);
        const txt = core.gpa.dupe(u8, task.text) catch {
            core.gpa.free(cid);
            return self.lose(target, .tool_progress);
        };
        self.received(target, .{ .tool_progress = .{ .call_id = cid, .text = txt } });
    };
}

/// Takes ownership of `text` and displays it instead of "Working".
fn setActivityText(self: *Loop, agent: *Node, text: ?[]const u8) void {
    if (agent.activity_text) |old| self.core.gpa.free(old);
    agent.activity_text = text;
    self.showActivity(agent);
    self.markWaitProgress(agent);
}

fn registerWaitJob(self: *Loop, agent: *Node, job: u32) void {
    if (job == 0) return;
    for (agent.wait_jobs.items) |existing| {
        if (existing == job) {
            self.markWaitProgress(agent);
            return;
        }
    }
    agent.wait_jobs.append(self.core.gpa, job) catch return;
    self.markWaitProgress(agent);
}

fn removeWaitJob(self: *Loop, job: u32) void {
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        var i: usize = 0;
        while (i < agent.wait_jobs.items.len) {
            if (agent.wait_jobs.items[i] == job) {
                _ = agent.wait_jobs.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }
}

fn markWaitProgress(self: *Loop, agent: *Node) void {
    if (agent.wait_jobs.items.len == 0) return;
    agent.wait_progress_dirty = true;
    self.wait_progress_dirty = true;
}

fn markWaitProgressById(self: *Loop, id: []const u8) void {
    if (id.len == 0) return;
    if (self.agentWith(id)) |agent| self.markWaitProgress(agent);
}

fn waitProgressText(self: *const Loop, agent: *const Node, buf: *[Reported.max_bytes]u8) []const u8 {
    var body_buf: [Reported.max_bytes]u8 = undefined;
    const body: []const u8 = blk: {
        if (agent.compacting) break :blk "compacting";
        if (agent.retry) |retry| {
            break :blk std.mem.print(&body_buf, "retrying ({d}/{d})", .{
                retry.attempt,
                retry.max_attempts,
            }) catch "retrying";
        }
        if (self.open_dialogs.findForAgent(agent.id)) |dialog| {
            const trimmed = std.mem.trim(u8, dialog.activity, " \t\r\n");
            break :blk if (trimmed.len > 0) trimmed else "waiting for input";
        }
        if (agent.activity_text) |text| {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            if (trimmed.len > 0) break :blk trimmed;
        }
        var first_tool: []const u8 = "";
        var extra_tools: usize = 0;
        for (self.calls.running.items) |call| {
            if (call.agent != agent or call.has_parent or call.name.len == 0) continue;
            if (first_tool.len == 0) {
                first_tool = call.name;
            } else {
                extra_tools += 1;
            }
        }
        if (first_tool.len > 0) {
            var name_buf: [128]u8 = undefined;
            const dotted = protocol.dottedToolNameBuf(&name_buf, first_tool);
            if (extra_tools > 0) {
                break :blk std.mem.print(&body_buf, "{s} (+{d})", .{ dotted, extra_tools }) catch dotted;
            }
            break :blk std.mem.print(&body_buf, "{s}", .{dotted}) catch dotted;
        }
        if (agent.machine().busy()) break :blk "working";
        const running = self.core.jobs.activeFor(agent.id);
        if (running == 1) break :blk "waiting on 1 job";
        if (running > 1) {
            break :blk std.mem.print(&body_buf, "waiting on {d} jobs", .{running}) catch "waiting on jobs";
        }
        break :blk "";
    };
    if (body.len == 0) return "";
    if (agent.work.step > 0) {
        const prefix = std.mem.print(buf, "step {d} \u{00b7} ", .{agent.work.step}) catch return "";
        const cut = content.cut(body, buf.len - prefix.len);
        @memcpy(buf[prefix.len..][0..cut], body[0..cut]);
        return buf[0 .. prefix.len + cut];
    }
    const cut = content.cut(body, buf.len);
    @memcpy(buf[0..cut], body[0..cut]);
    return buf[0..cut];
}

fn flushWaitProgress(self: *Loop) void {
    self.wait_progress_dirty = false;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (!agent.wait_progress_dirty) continue;
        agent.wait_progress_dirty = false;
        if (agent.wait_jobs.items.len == 0) continue;
        var buf: [Reported.max_bytes]u8 = undefined;
        const text = self.waitProgressText(agent, &buf);
        var i: usize = 0;
        while (i < agent.wait_jobs.items.len) {
            if (self.showJobProgress(agent.wait_jobs.items[i], text)) {
                i += 1;
            } else {
                _ = agent.wait_jobs.swapRemove(i);
            }
        }
    }
}

fn showJobProgress(self: *Loop, jid: u32, text: []const u8) bool {
    const result = self.core.jobs.updateProgress(self.core.gpa, jid, text) catch return true;
    const updated = switch (result) {
        .updated => |u| u,
        .unchanged => return true,
        .gone => return false,
    };
    if (updated.call_id.len == 0) {
        updated.deinit(self.core.gpa);
        return true;
    }
    if (self.core.currentRegistry().hasRenderProgress(updated.tool)) {
        self.dispatchRenderProgress(.{
            .agent = updated.agent,
            .job_id = updated.job_id,
            .seq = updated.seq,
            .call_id = updated.call_id,
            .tool = updated.tool,
            .summary = updated.summary,
            .text = updated.text,
        });
        return true;
    }
    defer updated.deinit(self.core.gpa);
    const target = self.agentWith(updated.agent) orelse return true;
    const cid = self.core.gpa.dupe(u8, updated.call_id) catch {
        self.lose(target, .tool_progress);
        return true;
    };
    const txt = self.core.gpa.print("{f}", .{std.unicode.fmtUtf8(updated.text)}) catch {
        self.core.gpa.free(cid);
        self.lose(target, .tool_progress);
        return true;
    };
    self.received(target, .{ .tool_progress = .{ .call_id = cid, .text = txt } });
    return true;
}

fn setRetry(self: *Loop, agent: *Node, retry: ?protocol.Retry) void {
    if (agent.retry) |old| old.deinit(self.core.gpa);
    agent.retry = retry;
    self.sendAgent(agent);
    self.markWaitProgress(agent);
}

fn sendAgent(self: *Loop, agent: *const Node) void {
    self.sendCopy(self.rootAgent(), .agent_updated, snapshotOf(agent));
}

/// Sends an update of each agent in the tree.
fn sendAgents(self: *Loop) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| self.sendAgent(agent);
}

/// Updates `agent.reported` and returns whether it changed.
fn syncActivity(self: *Loop, agent: *Node) bool {
    const wanted: ?protocol.Activity = switch (self.catalog) {
        .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
        .idle => if (agent.compacting) .{
            .text = "Compacting",
        } else if (agent.isActive()) .{
            .text = agent.activity_text orelse "Working",
        } else null,
    };
    const next: ?Reported = if (wanted) |activity| .from(activity) else null;
    if (Reported.same(agent.reported, next)) return false;
    agent.reported = next;
    return true;
}

/// Sends an update of `agent` when its activity changed.
fn showActivity(self: *Loop, agent: *Node) void {
    if (self.syncActivity(agent)) self.sendAgent(agent);
}

/// The first visible agent of the tree that runs, or the root when none runs.
fn runningAgent(self: *Loop) *Node {
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (!agent.hidden and agent.turn_started_ms != null) return agent;
    }
    return self.rootAgent();
}

fn sessionInfo(self: *Loop) protocol.SessionInfo {
    const gpa = self.core.gpa;
    const id = gpa.dupe(u8, self.core.id) catch return .{};
    const cwd = self.core.rootCwd(gpa) catch {
        gpa.free(id);
        return .{};
    };
    var preview: []u8 = &.{};
    {
        const history_guard = self.core.root.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        for (history_guard.value.history.items(.message)) |message| {
            if (message == .user and message.user.text.len > 0) {
                preview = session_dirs.formatPreview(gpa, message.user.text) catch &.{};
                break;
            }
        }
    }
    const title = self.core.titleOf("", gpa) catch &.{};
    const shown = self.runningAgent();
    const state: protocol.SessionInfo.State = if (self.open_dialogs.open.items.len > 0)
        .waiting
    else if (shown.turn_started_ms != null)
        .running
    else if (shown.failure != null)
        .failed
    else
        .idle;
    const text: []const u8 = switch (state) {
        .running => if (shown.reported) |*now| now.text() else "",
        .failed => shown.failure.?,
        .waiting => self.open_dialogs.open.items[0].dialog.activity,
        .idle => "",
    };
    return .{
        .id = id,
        .cwd = cwd,
        .title = title orelse &.{},
        .preview = preview,
        .state = state,
        .activity = gpa.dupe(u8, text) catch "",
        .jobs = std.math.cast(u32, self.core.jobs.running()) orelse std.math.maxInt(u32),
    };
}

fn sessionDetails(self: *Loop, agent: *const Node) protocol.AgentDetails {
    const gpa = self.core.gpa;
    const described = agent.describe();
    const id = gpa.dupe(u8, self.core.id) catch return .{};
    const agent_id = gpa.dupe(u8, described.id) catch {
        gpa.free(id);
        return .{};
    };
    const agent_name: []const u8 = if (described.name.len > 0) gpa.dupe(u8, described.name) catch &.{} else &.{};
    const title: []const u8 = if (described.title.len > 0) gpa.dupe(u8, described.title) catch &.{} else &.{};
    const cwd: []const u8 = if (described.cwd.len > 0) gpa.dupe(u8, described.cwd) catch &.{} else &.{};
    const model: []const u8 = if (described.model.len > 0) gpa.dupe(u8, described.model) catch &.{} else &.{};
    const journal_info = self.core.journalInfo(agent.id, gpa);
    const socket_path = self.core.socketPath(gpa) catch &.{};

    var user_messages: u32 = 0;
    var assistant_messages: u32 = 0;
    var tool_calls: u32 = 0;
    var tool_results: u32 = 0;
    var compactions: u32 = 0;
    const session: ?*Session = switch (agent.session.state) {
        .owned => |s| s,
        .borrowed => self.core.sessionWith(agent.id),
    };
    if (session) |s| {
        const history_guard = s.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        for (history_guard.value.history.items(.message)) |message| switch (message) {
            .user => user_messages += 1,
            .assistant => |assistant| {
                assistant_messages += 1;
                tool_calls += @intCast(assistant.tool_calls.len);
            },
            .tool_result => tool_results += 1,
            .summary => compactions += 1,
            .post => {},
        };
    }

    var active_agents: u32 = 0;
    var all = self.tree.iterate();
    while (all.next()) |node| {
        if (self.open_dialogs.holds(node.id) or (!node.hidden and node.turn_started_ms != null)) active_agents += 1;
    }

    var running_jobs: u32 = 0;
    var total_jobs: u32 = 0;
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        if (self.core.jobs.snapshot(arena_state.allocator())) |jobs| {
            total_jobs = @intCast(jobs.len);
            for (jobs) |job| {
                if (job.status == null) running_jobs += 1;
            }
        } else |_| {}
    }

    return .{
        .session_id = id,
        .agent_id = agent_id,
        .agent_name = agent_name,
        .title = title,
        .cwd = cwd,
        .journal_path = journal_info.path,
        .journal_bytes = journal_info.bytes,
        .socket_path = socket_path,
        .pid = @intCast(std.c.getpid()),
        .model = model,
        .level = described.level,
        .clients = @intCast(self.clients.uis.items.len),
        .agents = self.tree.count() + 1,
        .active_agents = active_agents,
        .running_jobs = running_jobs,
        .total_jobs = total_jobs,
        .user_messages = user_messages,
        .assistant_messages = assistant_messages,
        .tool_calls = tool_calls,
        .tool_results = tool_results,
        .compactions = compactions,
        .cache = self.cacheInfo(agent),
    };
}

/// The state of the session for a UI that attaches. Leaves out what memory
/// does not hold.
fn snapshot(self: *Loop, accept: []const []const u8) protocol.Snapshot {
    const gpa = self.core.gpa;
    return .{
        .session = self.describeSession(),
        .usage = self.core.usageReport(self.core.id),
        .dialogs = self.open_dialogs.copies(gpa),
        .agents = self.describeAgents() catch &.{},
        .jobs = self.describeJobs(accept) catch &.{},
        .surfaces = self.describeSurfaces(accept) catch &.{},
        .attachment_providers = deep.dupe(gpa, self.attachment_providers) catch &.{},
    };
}

fn flushSurfaces(self: *Loop) void {
    const gpa = self.core.gpa;
    var pending = self.core.surfaces.drainPending();
    defer pending.deinit(gpa);
    for (pending.items) |change| {
        switch (change) {
            .remove => |rem| {
                if (rem.persist) self.journalSurfaceRemove(rem.id, rem.time);
                self.send(.{ .surface_removed = rem.id });
            },
            .update => |upd| {
                switch (upd.journal) {
                    .none => {},
                    .remove => self.journalSurfaceRemove(upd.surface.id, upd.surface.updated_ms),
                    .upsert => |j| self.journalSurfaceUpsert(upd.surface, j.parts, j.data, j.data_file),
                }
                defer self.core.gpa.free(upd.content_ids);
                self.sendSurface(upd.surface, upd.content_ids);
            },
        }
    }
}

fn journalSurfaceUpsert(
    self: *Loop,
    surf: protocol.Surface,
    jparts: []const Journal.Display.Part,
    inline_data: []const u8,
    data_file: []const u8,
) void {
    const gpa = self.core.gpa;
    const root = self.rootAgent();
    switch (root.session.state) {
        .owned => |session| {
            session.recordSurface(
                surf.id,
                surf.agent,
                surf.title,
                jparts,
                inline_data,
                data_file,
                surf.actions,
                surf.updated_ms,
            );
            Journal.freeDisplayParts(gpa, jparts);
            if (inline_data.len > 0) gpa.free(inline_data);
            if (data_file.len > 0) gpa.free(data_file);
        },
        .borrowed => {
            if (dupeSurfaceMeta(gpa, surf, jparts, inline_data, data_file)) |meta| {
                root.pending_records.append(gpa, .{
                    .time = surf.updated_ms,
                    .kind = .{ .surface = meta },
                }) catch {
                    const item: PendingRecord = .{ .time = surf.updated_ms, .kind = .{ .surface = meta } };
                    item.deinit(gpa);
                };
            } else |_| {
                Journal.freeDisplayParts(gpa, jparts);
                if (inline_data.len > 0) gpa.free(inline_data);
                if (data_file.len > 0) gpa.free(data_file);
            }
        },
    }
}

fn journalSurfaceRemove(self: *Loop, surface_id: []const u8, time: i64) void {
    const gpa = self.core.gpa;
    const root = self.rootAgent();
    switch (root.session.state) {
        .owned => |session| session.recordSurfaceRemove(surface_id, time),
        .borrowed => {
            const copy = gpa.dupe(u8, surface_id) catch return;
            root.pending_records.append(gpa, .{
                .time = time,
                .kind = .{ .surface_remove = copy },
            }) catch gpa.free(copy);
        },
    }
}

fn dupeSurfaceMeta(
    gpa: Allocator,
    surf: protocol.Surface,
    jparts: []const Journal.Display.Part,
    inline_data: []const u8,
    data_file: []const u8,
) Allocator.Error!PendingRecord.SurfaceMeta {
    const copy = try deep.dupe(gpa, .{
        .id = surf.id,
        .agent = surf.agent,
        .title = surf.title,
        .actions = surf.actions,
    });
    return .{
        .id = copy.id,
        .agent = copy.agent,
        .title = copy.title,
        .parts = jparts,
        .data = inline_data,
        .data_file = data_file,
        .actions = copy.actions,
    };
}

fn surfaceAllowsAction(self: *const Loop, surface_id: []const u8, name: []const u8) bool {
    return self.core.surfaces.allowsAction(surface_id, name);
}

fn sendSurfaces(self: *Loop) void {
    const gpa = self.core.gpa;
    const items = self.core.surfaces.list(gpa) catch return;
    defer gpa.free(items);
    for (items) |item| {
        defer gpa.free(item.content_ids);
        self.sendSurface(item.surface, item.content_ids);
    }
}

fn sendSurface(self: *Loop, surface: protocol.Surface, ids: []const DeferredContent.Id) void {
    self.clients.offer = .{ .ids = ids, .converters = self.core.currentRegistry().converters };
    defer self.clients.offer = null;
    self.send(.{ .surface_updated = surface });
}

/// Surfaces for which a client receives other references with the converters
/// `next`.
fn surfacesChangedBy(self: *Loop, next: []const Converter) Allocator.Error![]const Surfaces.Listed {
    const gpa = self.core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const items = try self.core.surfaces.list(gpa);
    defer gpa.free(items);
    var changed: std.ArrayList(Surfaces.Listed) = .empty;
    errdefer {
        for (changed.items) |item| item.deinit(gpa);
        changed.deinit(gpa);
    }
    var rest: usize = 0;
    errdefer for (items[rest..]) |item| item.deinit(gpa);
    while (rest < items.len) {
        const item = items[rest];
        const same = try self.sameReferences(&arena_state, item, next);
        if (!same) try changed.append(gpa, item) else item.deinit(gpa);
        rest += 1;
    }
    return changed.toOwnedSlice(gpa);
}

fn sameReferences(
    self: *Loop,
    arena_state: *std.heap.ArenaAllocator,
    item: Surfaces.Listed,
    next: []const Converter,
) Allocator.Error!bool {
    const offer: DeferredContent.Offer = .{
        .ids = item.content_ids,
        .converters = self.core.currentRegistry().converters,
    };
    for (self.clients.uis.items) |ui| {
        defer _ = arena_state.reset(.retain_capacity);
        const accept = self.clients.acceptOf(ui.peer.serial);
        if (!try offer.sameWith(arena_state.allocator(), next, item.surface.parts, accept)) return false;
    }
    return true;
}

/// Copy of `body` with the content that a client accepts, and references to
/// the content of `offer` that the client can request.
fn offeredBody(
    gpa: Allocator,
    body: tools.content.Body,
    accept: []const []const u8,
    offer: ?DeferredContent.Offer,
) Allocator.Error!tools.content.Body {
    const offered = offer orelse return tools.content.negotiateBody(gpa, body, accept);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const referred = try offered.refer(arena_state.allocator(), body, accept);
    return tools.content.negotiateBody(gpa, referred, accept);
}

fn describeSurfaces(self: *Loop, accept: []const []const u8) Allocator.Error![]const protocol.Surface {
    const gpa = self.core.gpa;
    const items = try self.core.surfaces.list(gpa);
    defer {
        for (items) |item| item.deinit(gpa);
        gpa.free(items);
    }
    const out = try gpa.alloc(protocol.Surface, items.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |surface| surface.deinit(gpa);
        gpa.free(out);
    }
    for (items) |item| {
        var head = item.surface;
        head.parts = &.{};
        var surface = try head.dupe(gpa);
        errdefer surface.deinit(gpa);
        surface.parts = try offeredBody(gpa, item.surface.parts, accept, .{
            .ids = item.content_ids,
            .converters = self.core.currentRegistry().converters,
        });
        out[made] = surface;
        made += 1;
    }
    return out;
}

fn status(self: *Loop, reply: Reply, req: protocol.StatusRequest) void {
    const target = if (req.agent) |id|
        self.agentWith(id) orelse return self.fail(reply, .unknown_agent)
    else
        self.rootAgent();
    var result: protocol.Status = .{ .session = self.sessionInfo() };
    if (req.details) result.details = self.sessionDetails(target);
    if (req.agents) result.agents = self.describeAgents() catch &.{};
    if (req.jobs) result.jobs = self.describeJobs(self.clients.acceptOf(reply.to.serial)) catch &.{};
    if (req.dialogs) result.dialogs = self.open_dialogs.copies(self.core.gpa);
    if (req.models) result.models = self.choices() catch &.{};
    if (req.usage) result.usage = self.core.usageReport(target.id);
    if (req.vars) result.vars = .{
        .text = if (self.core.currentVars()) |vars| vars.snapshot(self.core.gpa) catch "" else "",
    };
    self.answer(reply, .{ .status = result });
}

fn describeJobs(self: *Loop, accept: []const []const u8) Allocator.Error![]const protocol.Job {
    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    const raw = try self.core.jobs.snapshot(arena_state.allocator());
    const gpa = self.core.gpa;
    const list = try gpa.alloc(protocol.Job, raw.len);
    var made: usize = 0;
    errdefer {
        for (list[0..made]) |item| item.deinit(gpa);
        gpa.free(list);
    }
    for (raw) |entry| {
        var job = try self.core.protocolJob(gpa, entry);
        errdefer job.deinit(gpa);
        const filtered = try tools.content.negotiateBody(gpa, job.result, accept);
        tools.content.deinitBody(gpa, job.result);
        job.result = filtered;
        list[made] = job;
        made += 1;
    }
    return list;
}

/// Copies of what UIs learn of every agent in the tree, the root first, then
/// by number.
fn describeAgents(self: *Loop) Allocator.Error![]const protocol.AgentSnapshot {
    const gpa = self.core.gpa;
    const list = try gpa.alloc(protocol.AgentSnapshot, self.tree.count() + 1);
    var made: usize = 0;
    errdefer {
        for (list[0..made]) |agent| agent.deinit(gpa);
        gpa.free(list);
    }
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        list[made] = try wire.own(protocol.AgentSnapshot, gpa, snapshotOf(agent));
        made += 1;
    }
    return list;
}

/// The metadata and turn state of `agent`. The result shares memory with
/// `agent`.
fn snapshotOf(agent: *const Node) protocol.AgentSnapshot {
    return snapshotBelow(agent, agent.parent());
}

fn snapshotBelow(agent: *const Node, above: ?*const Node) protocol.AgentSnapshot {
    return .{ .agent = agent.describeBelow(above), .state = turnStateOf(agent) };
}

/// The turn state of `agent`. The result shares memory with `agent`.
fn turnStateOf(agent: *const Node) protocol.AgentState {
    var state: protocol.AgentState = .{
        .started_ms = agent.turn_started_ms,
        .calls = agent.calls,
        .active_ms = agent.active_ms,
    };
    if (agent.turn_started_ms != null) {
        state.retry = agent.retry;
    } else if (agent.ended) |ended| {
        state.ended = .{ .reason = ended.reason, .time = ended.time, .@"error" = agent.failure };
    }
    if (agent.reported) |*shown| state.activity = .{ .text = shown.text(), .progress = shown.progress };
    return state;
}

fn parseTreeNumber(session_id: []const u8, raw: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, raw, session_id)) return null;
    const rest = raw[session_id.len..];
    if (rest.len < 2 or rest[0] != '/') return null;
    const num = std.fmt.parseInt(u32, rest[1..], 10) catch return null;
    return if (num == 0) null else num;
}

/// Tracks the active tool call from its messages so actions route
/// without locking.
fn observe(self: *Loop, agent: *Node, message: protocol.Message) void {
    switch (message) {
        .tool_started => |start| {
            const owner = self.calls.start(self.core.gpa, start, agent) catch return;
            self.publish();
            self.markWaitProgress(owner);
        },
        .tool_output => |output| self.calls.show(self.core.gpa, output.call_id, output.text),
        .tool_result => |result| if (self.calls.end(self.core.gpa, result.call_id)) |owner| {
            self.publish();
            self.markWaitProgress(owner);
        },
        else => {},
    }
}

/// Records the result of a call in a running batch, then sends it.
fn callFinished(self: *Loop, finished: Session.Batch.Finished) void {
    const batch = finished.batch;
    const session = batch.session;
    const outcome = &batch.results[finished.index];
    const call_id = batch.calls[finished.index].id;
    const result = outcome.state.done;
    const target = self.agentWith(session.id) orelse return;
    const time = self.clock();
    var id: ?u32 = null;
    if (target.journalRecorder()) |journal| {
        if (session.writeResult(journal, call_id, result, outcome.elapsed_ms, time)) |written| {
            id = written;
            session.noteRecordedId(written);
        } else |_| {
            target.unrecorded.store(true, .release);
            self.sendNoticeTo(
                target,
                .err,
                "cannot write the session file; the session is not recorded from here on",
            );
        }
    }
    outcome.settled = .{ .id = id, .time = time };
    const message = session.resultMessage(batch.stream, call_id, result, outcome.elapsed_ms, time, id) catch
        return self.lose(target, .tool_result);
    if (message) |made| self.received(target, made);
}

/// Records a display and sends it.
fn recordDisplay(self: *Loop, shown: Core.DisplayEvent) void {
    const gpa = self.core.gpa;
    defer gpa.free(shown.agent);
    defer Journal.freeDisplayParts(gpa, shown.parts);
    const target = self.agentWith(shown.agent) orelse return shown.message.deinit(gpa);
    var message = shown.message;
    if (target.journalRecorder()) |journal| {
        if (journal.display(shown.parts, message.display.time)) |id| {
            message.display.id = id;
            if (self.core.sessionWith(target.id)) |session| session.noteRecordedId(id);
        } else |_| {
            target.unrecorded.store(true, .release);
            self.sendNoticeTo(
                target,
                .err,
                "cannot write the session file; the session is not recorded from here on",
            );
        }
        self.syncIdleCompress(target);
    }
    self.received(target, message);
}

fn recordToolCall(self: *Loop, call: Core.ToolCallEvent) void {
    const gpa = self.core.gpa;
    const target = self.agentWith(call.agent) orelse {
        call.deinit(gpa);
        return;
    };
    var id: ?u32 = null;
    const unscoped_id = self.core.unscopeCallId(target.id, call.call_id);
    const unscoped_parent = if (call.parent_call_id) |p|
        self.core.unscopeCallId(target.id, p)
    else
        null;
    if (target.journalRecorder()) |journal| {
        if (journal.toolCallRecord(&.{
            .call_id = unscoped_id,
            .parent_call_id = unscoped_parent,
            .name = call.name,
            .args = call.args,
            .shown = call.shown,
            .time = call.time,
        })) |written| {
            id = written;
        } else |_| {
            target.unrecorded.store(true, .release);
            self.sendNoticeTo(
                target,
                .err,
                "cannot write the session file; the session is not recorded from here on",
            );
        }
    }
    if (self.core.sessionWith(target.id)) |session| {
        session.recordNestedCall(unscoped_id, unscoped_parent, call.name, call.args, call.time, id);
    }
    switch (call.shown) {
        .nothing => call.deinit(gpa),
        .view => |view| {
            gpa.free(call.agent);
            const summary = view.summary orelse content.Block{ .text = call.args };
            if (view.summary != null and call.args.len > 0) gpa.free(call.args);
            const display_name = if (view.name) |custom| blk: {
                gpa.free(call.name);
                break :blk custom;
            } else call.name;
            self.received(target, .{ .tool_call = .{
                .id = id,
                .call_id = call.call_id,
                .parent = call.parent_call_id,
                .name = display_name,
                .icon = view.icon,
                .summary = summary,
                .body = view.body orelse &.{},
            } });
        },
    }
}

fn recordToolResult(self: *Loop, result: Core.ToolResultEvent) void {
    const gpa = self.core.gpa;
    const target = self.agentWith(result.agent) orelse {
        result.deinit(gpa);
        return;
    };
    var id: ?u32 = null;
    const unscoped_id = self.core.unscopeCallId(target.id, result.call_id);
    const unscoped_parent = if (result.parent_call_id) |p|
        self.core.unscopeCallId(target.id, p)
    else
        null;
    if (target.journalRecorder()) |journal| {
        if (journal.toolResultRecord(&.{
            .call_id = unscoped_id,
            .parent_call_id = unscoped_parent,
            .is_error = result.is_error,
            .summary = result.summary,
            .parts = result.body,
            .time = result.time,
            .elapsed_ms = result.elapsed_ms,
            .details = result.details,
        })) |written| {
            id = written;
        } else |_| {
            target.unrecorded.store(true, .release);
            self.sendNoticeTo(
                target,
                .err,
                "cannot write the session file; the session is not recorded from here on",
            );
        }
    }
    if (self.core.sessionWith(target.id)) |session| {
        session.recordNestedResult(
            unscoped_id,
            unscoped_parent,
            result.is_error,
            result.body,
            result.details,
            result.time,
            id,
        );
    }
    gpa.free(result.agent);
    if (result.parent_call_id) |p| gpa.free(p);
    if (result.details.len > 0) gpa.free(result.details);
    if (result.hidden) {
        gpa.free(result.call_id);
        result.summary.deinit(gpa);
        tools.content.deinitBody(gpa, result.body);
        return;
    }
    self.received(target, .{ .tool_result = .{
        .id = id,
        .call_id = result.call_id,
        .is_error = result.is_error,
        .summary = result.summary,
        .body = result.body,
        .time = result.time,
        .elapsed_ms = result.elapsed_ms,
    } });
}

/// Keeps the first error of the turn of `agent` for its `idle`.
fn noteFailure(self: *Loop, agent: *Node, notice: Notice) void {
    if (notice.kind != .err or !agent.isActive() or agent.failure != null) return;
    agent.failure = self.core.gpa.dupe(u8, notice.text()) catch return;
}

fn received(self: *Loop, agent: *Node, message: protocol.Message) void {
    self.keep(agent, message);
    if (message == .tool_call and !message.tool_call.streaming) {
        self.calls.addPending(self.core.gpa, message.tool_call, agent);
        if (message.tool_call.parent == null) self.countCall(agent);
    }
    self.observe(agent, message);
    if (message == .notice) {
        var notice = message.notice;
        self.noteFailure(agent, notice);
        if (notice.agents.len == 0) {
            notice.agents = listOf(self.core.gpa, agent.id) catch {
                return (protocol.Message{ .notice = notice }).deinit(self.core.gpa);
            };
        }
        return self.sendTo(agent, .{ .notice = notice });
    }
    if (message == .usage) {
        self.clients.sendToAgent(self.core.gpa, agent.id, message);
        return self.sendUsageAbove(agent);
    }
    self.clients.send(self.core.gpa, agent.id, message);
}

fn countCall(self: *Loop, agent: *Node) void {
    agent.calls += 1;
    self.sendAgent(agent);
}

fn sendUsageAbove(self: *Loop, agent: *const Node) void {
    var each = agent.parent();
    while (each) |above| : (each = above.parent()) {
        const report = self.core.usageReport(above.id) orelse continue;
        self.clients.sendToAgent(self.core.gpa, above.id, .{ .usage = report });
    }
}

pub const keep_tw = tripwire.Module(enum { text_delta }, error{OutOfMemory});
pub const deliver_tw = tripwire.Module(enum { post }, error{OutOfMemory});

/// Keeps a copy of `message` when it is part of `agent`'s reply. Out of memory
/// marks `agent.streaming.lost` so `sendReply` reports the reply lost to
/// non-streaming subscribers after the journal persists it.
fn keep(self: *Loop, agent: *Node, message: protocol.Message) void {
    const gpa = self.core.gpa;
    const streaming = &agent.streaming;
    if (message == .reply_started) {
        streaming.time = message.reply_started.time;
        streaming.open = true;
        streaming.lost = false;
        return;
    }
    if (streaming.lost) return;
    switch (message) {
        .thinking_delta => |delta| streaming.thinking.appendSlice(gpa, delta) catch {
            streaming.lost = true;
        },
        .text_delta => |delta| {
            keep_tw.check(.text_delta) catch {
                streaming.lost = true;
                return;
            };
            streaming.text.appendSlice(gpa, delta) catch {
                streaming.lost = true;
            };
        },
        .stream_discarded => |discard| {
            streaming.text.shrinkRetainingCapacity(streaming.text.items.len -| discard.text);
            streaming.thinking.shrinkRetainingCapacity(streaming.thinking.items.len -| discard.thinking);
            for (discard.calls) |id| {
                var i: usize = 0;
                while (i < streaming.calls.items.len) {
                    if (std.mem.eql(u8, streaming.calls.items[i].message.tool_call.call_id, id)) {
                        var removed = streaming.calls.orderedRemove(i);
                        removed.deinit(gpa);
                    } else {
                        i += 1;
                    }
                }
            }
        },
        .tool_call => |call| {
            if (call.parent != null) return;
            const copy: protocol.Message = .{
                .tool_call = wire.own(@TypeOf(call), gpa, call) catch {
                    streaming.lost = true;
                    return;
                },
            };
            for (streaming.calls.items) |*entry| {
                if (std.mem.eql(u8, entry.message.tool_call.call_id, call.call_id)) {
                    entry.deinit(gpa);
                    entry.* = .{ .message = copy };
                    return;
                }
            }
            streaming.calls.append(gpa, .{ .message = copy }) catch {
                copy.deinit(gpa);
                streaming.lost = true;
            };
        },
        .tool_progress => |prog| {
            for (streaming.calls.items) |*entry| {
                if (!entry.message.tool_call.streaming) continue;
                if (!std.mem.eql(u8, entry.message.tool_call.call_id, prog.call_id)) continue;
                const copy = gpa.dupe(u8, prog.text) catch return;
                if (entry.progress) |old| gpa.free(old);
                entry.progress = copy;
                return;
            }
        },
        else => {},
    }
}

fn openDialog(self: *Loop, dialog: dialogs.Dialog, handler: Core.DialogHandler) void {
    const gpa = self.core.gpa;
    show: {
        if (self.tree.stopping) break :show;
        self.open_dialogs.add(gpa, dialog, handler) catch break :show;
        self.markWaitProgressById(dialog.agent);
        self.send(.{ .dialog_opened = dialog });
        return;
    }
    const id = dialog.id;
    dialog.deinit(gpa);
    self.deliver(handler, .{ .id = id, .answer = .cancel });
}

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
fn closeDialog(self: *Loop, index: usize) Core.DialogHandler {
    self.markWaitProgressById(self.open_dialogs.open.items[index].dialog.agent);
    return self.open_dialogs.remove(self.core.gpa, index);
}

fn cancelDialogs(self: *Loop) void {
    {
        self.open_dialogs.open.lockPointers();
        defer self.open_dialogs.open.unlockPointers();
        for (self.open_dialogs.open.items) |open| {
            const id = open.dialog.id;
            self.markWaitProgressById(open.dialog.agent);
            open.dialog.deinit(self.core.gpa);
            self.deliver(open.handler, .{ .id = id, .answer = .cancel });
            self.send(.{ .dialog_closed = id });
        }
    }
    self.open_dialogs.open.clearRetainingCapacity();
}

fn refreshCustomActions(self: *Loop) bool {
    const core = self.core;
    const caller = core.caller orelse return false;
    const list_fn = caller.list orelse return false;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const listed = list_fn(caller.ctx, arena_state.allocator()) catch return false;
    if (deep.eql(listed, self.custom_actions)) return false;
    const copy = deep.dupe(core.gpa, listed) catch return false;
    self.clients.custom_actions = copy;
    deep.deinit(core.gpa, self.custom_actions);
    self.custom_actions = copy;
    return true;
}

fn refreshAttachmentProviders(self: *Loop) bool {
    const core = self.core;
    const listed = core.currentRegistry().advertisedAttachments(core.gpa) catch {
        self.lose(self.rootAgent(), .actions);
        return false;
    };
    if (deep.eql(listed, self.attachment_providers)) {
        deep.deinit(core.gpa, listed);
        return false;
    }
    deep.deinit(core.gpa, self.attachment_providers);
    self.attachment_providers = listed;
    return true;
}

/// Contextual core actions that `agent` can run now: `recall`, `send_now`,
/// `interrupt`, `compact`, `mcp_refresh`, `mcp_connect`,
/// `set_transcription_model`, `convert`, `complete`, and `stop`.
fn coreAvailable(self: *Loop, agent: *const Node, buffer: []actions.Available) []const actions.Available {
    assert(buffer.len >= 10);
    var count: usize = 0;
    const reg = self.core.currentRegistry();
    const dynamic = reg.dynamic;
    const has_mcp_refresh = if (dynamic) |dyn| dyn.refresh != null else false;
    const has_mcp_connect = if (dynamic) |dyn| dyn.connect != null else false;
    const has_transcription_models = self.canSwitchTranscriptionModel();
    const has_complete = reg.hasCompletableAttachment();
    if (self.selectionOf(agent).isNone()) {
        if (self.functions > 0) {
            buffer[count] = actions.interrupt;
            count += 1;
        }
        if (has_mcp_refresh) {
            buffer[count] = actions.mcp_refresh;
            count += 1;
        }
        if (has_mcp_connect) {
            buffer[count] = actions.mcp_connect;
            count += 1;
        }
        if (has_transcription_models) {
            buffer[count] = actions.set_transcription_model;
            count += 1;
        }
        if (self.requested.available()) |convert| {
            buffer[count] = convert;
            count += 1;
        }
        if (has_complete) {
            buffer[count] = actions.complete;
            count += 1;
        }
        if (!self.tree.subtreeQuiescent(agent.number)) {
            buffer[count] = actions.stop;
            count += 1;
        }
        return buffer[0..count];
    }
    if (agent.queued.items.len > 0) {
        buffer[count] = actions.recall;
        count += 1;
        const steerable = !agent.machine().interrupted and agent.pending_interrupt != .stop;
        if (agent.isActive() and !self.tree.stopping and steerable) {
            buffer[count] = actions.send_now;
            count += 1;
        }
    }
    if (agent.isActive() or self.functions > 0) {
        buffer[count] = actions.interrupt;
        count += 1;
    }
    if (!agent.isActive() and self.selectionUsable(agent)) {
        buffer[count] = actions.compact;
        count += 1;
    }
    if (has_mcp_refresh) {
        buffer[count] = actions.mcp_refresh;
        count += 1;
    }
    if (has_mcp_connect) {
        buffer[count] = actions.mcp_connect;
        count += 1;
    }
    if (has_transcription_models) {
        buffer[count] = actions.set_transcription_model;
        count += 1;
    }
    if (self.requested.available()) |convert| {
        buffer[count] = convert;
        count += 1;
    }
    if (has_complete) {
        buffer[count] = actions.complete;
        count += 1;
    }
    if (!self.tree.subtreeQuiescent(agent.number)) {
        buffer[count] = actions.stop;
        count += 1;
    }
    return buffer[0..count];
}

fn publish(self: *Loop) void {
    self.publishAll(false);
}

fn publishForced(self: *Loop) void {
    self.publishAll(true);
}

fn publishAll(self: *Loop, force: bool) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        agent.quiescent = agent.machine().quiescent();
        self.publishFor(agent, force);
    }
}

fn publishFor(self: *Loop, agent: *Node, force: bool) void {
    self.publishCalls(agent);
    const core = self.core;
    var buffer: [16]actions.Available = undefined;
    const builtin = self.coreAvailable(agent, &buffer);
    const custom = self.custom_actions;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const listed = arena_state.allocator().alloc(actions.Available, builtin.len + custom.len) catch {
        return self.lose(agent, .actions);
    };
    @memcpy(listed[0..builtin.len], builtin);
    for (custom, listed[builtin.len..]) |entry, *dst| dst.* = entry.available;
    if (!force and deep.eql(@as([]const actions.Available, listed), agent.published)) return;

    const copy = deep.dupe(core.gpa, listed) catch return self.lose(agent, .actions);
    {
        const shared = deep.dupe(core.gpa, copy) catch {
            deep.deinit(core.gpa, copy);
            return self.lose(agent, .actions);
        };
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        if (status_guard.value.sessionWith(&core.root, agent.id)) |session| {
            deep.deinit(core.gpa, session.available);
            session.available = shared;
            session.core_actions = builtin.len;
        } else deep.deinit(core.gpa, shared);
    }
    deep.deinit(core.gpa, agent.published);
    agent.published = copy;
    self.sendActions(agent);
}

/// Copies the running calls of `agent` to its session for `Core.callList`
/// when they changed.
fn publishCalls(self: *Loop, agent: *const Node) void {
    const core = self.core;
    const status_guard = core.status.lock(core.io);
    defer status_guard.unlock(core.io);
    const session = status_guard.value.sessionWith(&core.root, agent.id) orelse return;
    var count: usize = 0;
    const same = for (self.calls.running.items) |call| {
        if (call.agent != agent) continue;
        if (count == session.running_calls.len) break false;
        if (!std.mem.eql(u8, call.id, session.running_calls[count].id)) break false;
        count += 1;
    } else count == session.running_calls.len;
    if (same) return;

    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: std.ArrayList(Core.RunningCall) = .empty;
    for (self.calls.running.items) |call| {
        if (call.agent != agent) continue;
        const hints = arena.alloc(ui_status.Hint, call.actions.len) catch return;
        for (call.actions, hints) |action, *hint| {
            hint.* = .{ .name = action.name, .label = action.label, .description = action.description };
        }
        list.append(arena, .{ .id = call.id, .name = call.name, .actions = hints }) catch return;
    }
    const copy = deep.dupe(core.gpa, @as([]const Core.RunningCall, list.items)) catch return;
    deep.deinit(core.gpa, session.running_calls);
    session.running_calls = copy;
}

fn sendActions(self: *Loop, agent: *const Node) void {
    const copy = deep.dupe(self.core.gpa, agent.published) catch return self.lose(agent, .actions);
    self.sendTo(agent, .{ .actions = copy });
}

/// Runs the action `name` of the core with the arguments `args_json`,
/// which may be empty. Returns false when it cannot run now.
fn runAction(
    self: *Loop,
    agent: *Node,
    from: ActionCaller,
    name: []const u8,
    call_id: []const u8,
    args_json: []const u8,
) bool {
    const core = self.core;
    const caller_serial: ?u32 = switch (from) {
        .client => |client| client.serial,
        .core => null,
    };
    if (std.mem.eql(u8, name, actions.interrupt.name)) {
        const stopped = self.functions > 0;
        if (stopped) if (core.caller) |caller| caller.stop(caller.ctx);
        agent.return_to = caller_serial;
        const ran = self.interrupt(agent) or stopped;
        if (!ran) agent.return_to = null;
        return ran;
    }
    if (std.mem.eql(u8, name, actions.stop.name)) {
        if (self.tree.subtreeQuiescent(agent.number)) return false;
        if (!agent.machine().quiescent()) agent.return_to = caller_serial;
        self.stopAgent(agent);
        return true;
    }
    if (std.mem.eql(u8, name, actions.recall.name)) {
        if (agent.queued.items.len == 0) return false;
        agent.return_to = caller_serial;
        const before = agent.queued.items.len;
        self.returnQueued(agent);
        self.advanceAgent(agent, .{ .unqueued = @intCast(before - agent.queued.items.len) });
        self.publish();
        return true;
    }
    if (std.mem.eql(u8, name, actions.send_now.name)) {
        if (agent.queued.items.len == 0) return false;
        return self.steer(agent);
    }
    if (std.mem.eql(u8, name, actions.compact.name)) {
        if (agent.isActive() or agent.session.isBorrowed() or self.tree.stopping) return false;
        if (!self.selectionUsable(agent)) return false;
        return self.startCompact(agent, args_json);
    }
    const call = self.calls.find(agent, call_id) orelse return false;
    for (call.actions) |action| {
        if (!std.mem.eql(u8, action.name, name)) continue;
        if (std.mem.eql(u8, name, actions.tool_stop.name)) {
            return agent.call_controls.stop(core.io, call.id);
        }
        if (std.mem.eql(u8, name, actions.tool_background.name)) {
            return agent.call_controls.background(core.io, call.id);
        }
        return false;
    }
    return false;
}

fn rootAgent(self: *const Loop) *Node {
    return self.tree.node(0);
}

/// Whether `agent` runs, runs hooks or compacts.
fn isBusy(agent: *const Node) bool {
    return agent.isActive() or agent.session.isBorrowed();
}

/// The wire state of `agent`: `running` while busy, else `idle`.
fn stateOf(agent: *const Node) Node.State {
    return if (isBusy(agent)) .running else .idle;
}

/// Sends `agent`'s activity and actions when its activity, state, or
/// quiescence changed. A quiescence change also updates ancestor agents' actions.
fn showState(self: *Loop, agent: *Node) void {
    const now = stateOf(agent);
    const now_quiescent = agent.machine().quiescent();
    const state_changed = now != agent.state;
    const quiescence_changed = now_quiescent != agent.quiescent;
    const activity_changed = self.syncActivity(agent);
    if (!state_changed and !quiescence_changed and !activity_changed) return;
    agent.state = now;
    agent.quiescent = now_quiescent;
    if (activity_changed) self.sendAgent(agent);
    if (state_changed or quiescence_changed) self.publishFor(agent, false);
    if (!quiescence_changed) return;
    var above = self.tree.parent(agent.number);
    while (above) |number| : (above = self.tree.parent(number)) self.publishFor(self.tree.node(number), false);
}

fn showStates(self: *Loop) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const active = self.core.jobs.activeFor(agent.id);
        if (active != agent.running_jobs) {
            agent.running_jobs = active;
            self.markWaitProgress(agent);
        }
        const running = self.hasRunningJobs(agent);
        if (running != agent.machine().has_jobs) {
            self.advanceAgent(agent, .{ .jobs_running = running });
        } else {
            self.showState(agent);
        }
    }
}

/// Ends `agent`'s run. The agents and jobs that it started keep running.
/// False when it has no turn.
fn interrupt(self: *Loop, agent: *Node) bool {
    if (!isBusy(agent)) return false;
    agent.abort.set(self.core.io);
    if (agent.session.isOwned()) {
        agent.pending_interrupt = null;
        self.advanceAgent(agent, .{ .interrupt = .stop });
    } else {
        agent.pending_interrupt = .stop;
    }
    return true;
}

/// Stops `agent` and every busy agent below it. Each ends its turn and stops
/// its jobs, then becomes quiescent and runs again only for a new prompt.
fn stopAgent(self: *Loop, agent: *Node) void {
    self.interruptStopped(self.tree.stop(agent.number));
}

/// Ends the turn of each agent in `stopped`. An agent whose session a worker
/// holds ends its turn when the worker returns.
fn interruptStopped(self: *Loop, stopped: Tree.Stopped) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var each = stopped;
    while (each.next()) |agent| {
        agent.abort.set(self.core.io);
        if (agent.session.isOwned()) {
            self.advanceAgent(agent, .{ .interrupt = .stop });
        } else {
            agent.pending_interrupt = .stop;
        }
    }
}

/// Interrupts `agent`'s active step without a notice so newly queued input runs
/// immediately in the same turn. False when `agent` is idle or already stopping.
fn steer(self: *Loop, agent: *Node) bool {
    const machine = agent.machine();
    if (!isBusy(agent) or self.tree.stopping or machine.interrupted or agent.pending_interrupt == .stop) return false;
    const steerable = machine.compacting or machine.state == .running or machine.state == .before_end;
    if (!steerable) return false;
    agent.abort.set(self.core.io);
    if (agent.session.isOwned()) {
        agent.pending_interrupt = null;
        self.advanceAgent(agent, .{ .interrupt = .steer });
    } else if (agent.pending_interrupt == null) {
        agent.pending_interrupt = .steer;
    }
    return true;
}

const ActionRun = enum { ran, pending, unknown, invalid, busy };

const ActionCaller = union(enum) {
    core,
    client: struct {
        serial: u32,
        ui_name: ?[]const u8,
        surface: []const u8 = "",
    },
};

fn parseActionOptions(gpa: Allocator, json: []const u8) !actions.OptionsResult {
    if (json.len == 0) return .{};
    var parsed = try std.json.parseFromSlice(actions.OptionsResult, gpa, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return deep.dupe(gpa, parsed.value);
}

fn runNamedAction(
    self: *Loop,
    agent: *Node,
    from: ActionCaller,
    name: []const u8,
    call_id: []const u8,
    args_json: []const u8,
    reply: ?Reply,
) ActionRun {
    if (std.mem.eql(u8, name, actions.mcp_refresh.name)) {
        return self.startMcpAction(.refresh, args_json, reply);
    }
    if (std.mem.eql(u8, name, actions.mcp_connect.name)) {
        return self.startMcpAction(.connect, args_json, reply);
    }
    if (std.mem.eql(u8, name, actions.convert.name)) {
        return self.convertBlock(agent, args_json, reply orelse return .unknown);
    }
    if (std.mem.eql(u8, name, actions.complete.name)) {
        return self.startComplete(agent, args_json, reply orelse return .unknown);
    }
    if (std.mem.eql(u8, name, actions.set_transcription_model.name)) {
        return self.setTranscriptionModel(args_json);
    }
    if (self.runAction(agent, from, name, call_id, args_json)) return .ran;
    for (self.custom_actions) |entry| {
        if (!std.mem.eql(u8, entry.available.name, name)) continue;
        switch (from) {
            .core => {},
            .client => |client| {
                if (!entry.allows(client.ui_name)) return .unknown;
            },
        }
        if (!actions.hasRequiredArgs(self.core.gpa, entry.available.params, args_json)) return .invalid;
        break;
    }
    const core = self.core;
    const caller = core.caller orelse return .unknown;
    const lookup = caller.lookup orelse return .unknown;
    const function = lookup(caller.ctx, name) orelse return .unknown;
    const peer: ?u32 = switch (from) {
        .core => null,
        .client => |client| client.serial,
    };
    const done = core.actionDone(reply) catch return .busy;
    caller.call(caller.ctx, function, args_json, peer, agent.id, done) catch {
        core.cancelActionDone(done);
        return .busy;
    };
    self.functions += 1;
    self.publish();
    return .pending;
}

fn runActionOptions(
    self: *Loop,
    agent: *Node,
    serial: u32,
    ui_name: ?[]const u8,
    name: []const u8,
    param: []const u8,
    args_json: []const u8,
    reply: Reply,
) ActionRun {
    const takes_server = std.mem.eql(u8, name, actions.mcp_refresh.name) or
        std.mem.eql(u8, name, actions.mcp_connect.name);
    if (takes_server and std.mem.eql(u8, param, "server")) {
        return self.answerMcpServerOptions(reply);
    }
    if (std.mem.eql(u8, name, actions.set_transcription_model.name) and std.mem.eql(u8, param, "model")) {
        return self.answerTranscriptionModelOptions(reply);
    }
    for (self.custom_actions) |entry| {
        if (!std.mem.eql(u8, entry.available.name, name)) continue;
        if (!entry.allows(ui_name)) return .unknown;
        break;
    }
    const core = self.core;
    const caller = core.caller orelse return .unknown;
    const lookup_param = caller.lookup_param orelse return .unknown;
    const call_options = caller.call_options orelse return .unknown;
    const function = lookup_param(caller.ctx, name, param) orelse return .unknown;
    const done = core.actionOptionsDone(reply) catch return .busy;
    call_options(caller.ctx, function, args_json, serial, agent.id, done) catch {
        core.cancelActionDone(done);
        return .busy;
    };
    self.functions += 1;
    self.publish();
    return .pending;
}

fn parseOptionalServerArg(gpa: Allocator, args_json: []const u8) error{ Invalid, OutOfMemory }!?[]u8 {
    if (args_json.len == 0) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.Invalid;
    const val = parsed.value.object.get("server") orelse return null;
    return switch (val) {
        .null => null,
        .string => |s| if (s.len == 0) null else try gpa.dupe(u8, s),
        else => error.Invalid,
    };
}

fn convertBlock(self: *Loop, agent: *const Node, args_json: []const u8, reply: Reply) ActionRun {
    const core = self.core;
    if (self.requested.available() == null) return .unknown;
    if (self.tree.stopping) return .busy;
    const parsed = std.json.parseFromSlice(actions.ConvertArgs, core.gpa, args_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| return switch (err) {
        error.OutOfMemory => .busy,
        else => .invalid,
    };
    defer parsed.deinit();
    const outcome = self.requested.request(core, reply, .{
        .agent_id = agent.id,
        .ui = self.clients.uiName(reply.to.serial) orelse "",
        .accept = self.clients.acceptOf(reply.to.serial),
        .args = parsed.value,
    }) catch return .busy;
    switch (outcome) {
        .pending => self.startContent(),
        .ready => |json| self.answer(reply, .{ .action_run = .{ .text = json } }),
        .busy => return .busy,
        .invalid => return .invalid,
    }
    return .pending;
}

fn readContent(self: *Loop, reply: Reply, id: []const u8, options: []const u8) void {
    if (self.tree.stopping) return self.fail(reply, .busy);
    const outcome = self.requested.read(self.core, reply, .{
        .id = id,
        .ui = self.clients.uiName(reply.to.serial) orelse "",
        .accept = self.clients.acceptOf(reply.to.serial),
        .options = options,
    }) catch return self.fail(reply, .busy);
    switch (outcome) {
        .pending => self.startContent(),
        .ready => |result| self.answer(reply, .{ .content_read = result }),
        .busy => self.fail(reply, .busy),
        .invalid => self.fail(reply, .invalid),
    }
}

/// Starts the requests that wait, or refuses them when none can start.
fn startContent(self: *Loop) void {
    if (self.requested.start(self.core)) return;
    while (self.requested.takeQueued()) |job| {
        for (job.waiters.items) |reply| self.fail(reply, .busy);
        job.destroy(self.core.gpa);
    }
}

fn answerContent(self: *Loop, job: *ContentQueue.Job) void {
    const gpa = self.core.gpa;
    defer job.destroy(gpa);
    for (job.waiters.items) |reply| switch (job.task) {
        .block => if (gpa.dupe(u8, if (job.result == .block) job.result.block else "")) |copy|
            self.answer(reply, .{ .action_run = .{ .text = copy } })
        else |_|
            self.fail(reply, .busy),
        .content => if (deep.dupe(
            gpa,
            if (job.result == .content) @as(?content.ContentResult, job.result.content.value) else null,
        )) |copy|
            self.answer(reply, .{ .content_read = copy })
        else |_|
            self.fail(reply, .busy),
    };
}

fn reloadContent(self: *Loop) void {
    self.requested.reload(self.core.gpa, self.core.currentRegistry()) catch self.lose(self.rootAgent(), .actions);
}

fn startMcpAction(self: *Loop, kind: Core.McpTask.Kind, args_json: []const u8, reply: ?Reply) ActionRun {
    const core = self.core;
    const dyn = core.currentRegistry().dynamic orelse return .unknown;
    const offered = switch (kind) {
        .refresh => dyn.refresh != null,
        .connect => dyn.connect != null,
    };
    if (!offered) return .unknown;
    const server = parseOptionalServerArg(core.gpa, args_json) catch |err| switch (err) {
        error.Invalid => return .invalid,
        error.OutOfMemory => return .busy,
    };
    self.runMcpAction(kind, dyn, server, reply) catch return .busy;
    return .pending;
}

/// Starts a worker that runs `kind` for `server`. Takes ownership of `server`.
fn runMcpAction(self: *Loop, kind: Core.McpTask.Kind, dyn: Dynamic, server: ?[]u8, reply: ?Reply) !void {
    const core = self.core;
    errdefer if (server) |name| core.gpa.free(name);
    const done = try core.actionDoneWorker(reply);
    errdefer core.cancelActionDone(done);
    const task = try core.gpa.create(Core.McpTask);
    errdefer core.gpa.destroy(task);
    task.* = .{ .kind = kind, .dyn = dyn, .server = server, .done = done };
    try self.workers.start(core.io, Core.runMcpTask, .{ core, task });
}

const max_prepare_workers: u32 = 8;
const max_transcribe_workers: u32 = 4;
const max_complete_workers: u32 = 8;

fn startComplete(self: *Loop, agent: *const Node, args_json: []const u8, reply: Reply) ActionRun {
    const core = self.core;
    if (args_json.len == 0) return .invalid;
    const parsed = std.json.parseFromSlice(
        actions.CompleteArgs,
        core.gpa,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch return .invalid;
    defer parsed.deinit();
    if (parsed.value.provider.len == 0) return .invalid;
    const entry = core.currentRegistry().attachmentProvider(parsed.value.provider) orelse return .unknown;
    if (entry.complete == null) return .unknown;
    if (self.complete_workers >= max_complete_workers) return .busy;
    const task = createCompleteTask(core, agent, entry, parsed.value.query, &self.complete_abort, reply) catch
        return .busy;
    self.workers.start(core.io, Core.runComplete, .{ core, task }) catch {
        const done = task.done;
        task.deinit(core.gpa);
        core.cancelActionDone(done);
        return .busy;
    };
    self.complete_workers += 1;
    return .pending;
}

const AttachmentEnvError = error{ OutOfMemory, PlaceUnavailable };

fn buildAttachmentEnv(core: *Core, agent: *const Node, arena: Allocator) AttachmentEnvError!tools.Env {
    switch (agent.session.state) {
        .owned => |session| return session.attachmentEnv(arena),
        .borrowed => {
            const place = core.placeFor(agent.cwd) catch return error.PlaceUnavailable;
            defer core.leave(place);
            const env: tools.Env = .{
                .io = core.io,
                .gpa = core.gpa,
                .environ = core.environ,
                .sandbox = place.sandbox,
                .metadata = .{
                    .session = if (core.recorded()) core.id else null,
                    .cwd = agent.cwd,
                    .agent_id = agent.id,
                    .parent = if (agent.parent()) |parent| parent.id else null,
                },
            };
            return env.dupe(arena);
        },
    }
}

fn createCompleteTask(
    core: *Core,
    agent: *const Node,
    entry: *const AttachmentProvider,
    query: []const u8,
    abort: *const Latch,
    reply: Reply,
) AttachmentEnvError!*Core.CompleteTask {
    const gpa = core.gpa;
    const done = try core.actionDoneComplete(reply);
    errdefer core.cancelActionDone(done);
    const query_copy = try gpa.dupe(u8, query);
    errdefer gpa.free(query_copy);
    const task = try gpa.create(Core.CompleteTask);
    errdefer gpa.destroy(task);
    task.* = .{
        .entry = entry,
        .query = query_copy,
        .about_arena = .init(gpa),
        .env = undefined,
        .abort = abort,
        .done = done,
    };
    errdefer task.about_arena.deinit();
    task.env = try buildAttachmentEnv(core, agent, task.about_arena.allocator());
    return task;
}

/// Whether a transcription model other than the active one can be selected.
fn canSwitchTranscriptionModel(self: *Loop) bool {
    const core = self.core;
    if (core.status.inner.transcription_model == .disabled) return false;
    return core.countTranscriptionModels() > @intFromBool(core.hasTranscriptionModel());
}

fn setTranscriptionModel(self: *Loop, args_json: []const u8) ActionRun {
    const core = self.core;
    if (!self.canSwitchTranscriptionModel()) return .unknown;
    const parsed = std.json.parseFromSlice(
        actions.SetTranscriptionModelArgs,
        core.gpa,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch |err| return switch (err) {
        error.OutOfMemory => .busy,
        else => .invalid,
    };
    defer parsed.deinit();
    const wanted = parsed.value.model;
    if (std.mem.eql(u8, wanted, actions.SetTranscriptionModelArgs.automatic)) {
        core.setTranscriptionModel(.auto) catch return .busy;
    } else {
        const index = models.indexOf(core.status.inner.models, wanted) orelse return .invalid;
        if (!core.usableTranscription(&core.status.inner.models[index])) return .invalid;
        core.setTranscriptionModel(.{ .named = core.status.inner.full_names[index] }) catch return .busy;
    }
    self.flushVars(self.rootAgent());
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| self.lose(self.rootAgent(), .models);
    self.publish();
    return .ran;
}

fn answerTranscriptionModelOptions(self: *Loop, reply: Reply) ActionRun {
    const core = self.core;
    if (!self.canSwitchTranscriptionModel()) return .unknown;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const result = self.transcriptionModelOptions(arena_state.allocator()) catch return .busy;
    const copy = deep.dupe(core.gpa, result) catch return .busy;
    self.answer(reply, .{ .action_options = copy });
    return .pending;
}

fn transcriptionModelOptions(self: *Loop, arena: Allocator) Allocator.Error!actions.OptionsResult {
    const core = self.core;
    const automatic = core.automaticTranscriptionModel();
    const state = &core.status.inner;
    const current: ?usize = switch (state.transcription_model) {
        .named => |name| models.indexOf(state.models, name),
        .auto, .disabled => null,
    };
    var options: std.ArrayList(actions.ParamOption) = .empty;
    try options.append(arena, .{
        .label = "Automatic",
        .detail = if (automatic) |index| state.full_names[index] else "",
        .value = .{ .text = "\"" ++ actions.SetTranscriptionModelArgs.automatic ++ "\"" },
    });
    var selected: u32 = 0;
    for (state.models, state.full_names, 0..) |*entry, name, index| {
        if (!core.usableTranscription(entry)) continue;
        if (index == current) selected = @intCast(options.items.len);
        try options.append(arena, .{
            .label = name,
            .value = .{ .text = try std.json.Stringify.valueAlloc(arena, name, .{}) },
        });
    }
    return .{ .options = options.items, .selected = try arena.dupe(u32, &.{selected}) };
}

fn createPreparePromptTask(
    core: *Core,
    agent: *const Node,
    reply: Reply,
    text: []const u8,
    submitted: []const attachments.PromptAttachment,
    audio: ?content.Audio,
    medium: protocol.PromptMedium,
    interrupt_now: bool,
    abort: *Latch,
) (AttachmentEnvError || error{ InvalidMediaType, EmptyAudio, TooLarge, InvalidBase64 })!*Core.PreparePromptTask {
    const gpa = core.gpa;
    const decoded: ?Core.DecodedAudio = if (audio) |a| blk: {
        const audio_bytes = try content.decodeAudio(gpa, a);
        errdefer gpa.free(audio_bytes);
        const media_type = try gpa.dupe(u8, a.media_type);
        break :blk .{ .data = audio_bytes, .media_type = media_type };
    } else null;
    errdefer if (decoded) |d| d.deinit(gpa);
    const agent_id = try gpa.dupe(u8, agent.id);
    errdefer gpa.free(agent_id);
    const submitted_copy = try attachments.dupeSubmitted(gpa, submitted);
    errdefer attachments.deinitSubmitted(gpa, submitted_copy);
    const bindings = try captureProviderBindings(gpa, core.currentRegistry(), submitted);
    errdefer {
        for (bindings) |binding| gpa.free(binding.name);
        if (bindings.len > 0) gpa.free(bindings);
    }
    const task = try gpa.create(Core.PreparePromptTask);
    task.* = .{
        .reply = reply,
        .agent = agent_id,
        .text = text,
        .submitted = submitted_copy,
        .providers = bindings,
        .about_arena = .init(gpa),
        .env = undefined,
        .medium = medium,
        .interrupt = interrupt_now,
        .audio = decoded,
        .abort = abort,
    };
    errdefer {
        task.about_arena.deinit();
        gpa.destroy(task);
    }
    task.env = try buildAttachmentEnv(core, agent, task.about_arena.allocator());
    return task;
}

fn captureProviderBindings(
    gpa: Allocator,
    reg: *const Registry,
    submitted: []const attachments.PromptAttachment,
) Allocator.Error![]const Core.ProviderBinding {
    var list: std.ArrayList(Core.ProviderBinding) = .empty;
    errdefer {
        for (list.items) |binding| gpa.free(binding.name);
        list.deinit(gpa);
    }
    for (submitted) |item| {
        const ref = switch (item.kind) {
            .reference => |r| r,
            .image, .paste => continue,
        };
        var found = false;
        for (list.items) |existing| {
            if (std.mem.eql(u8, existing.name, ref.provider)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        const name = try gpa.dupe(u8, ref.provider);
        list.append(gpa, .{
            .name = name,
            .entry = reg.attachmentProvider(ref.provider),
        }) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return list.toOwnedSlice(gpa);
}

fn hasReferenceAttachment(items: []const attachments.PromptAttachment) bool {
    for (items) |item| {
        if (item.kind == .reference) return true;
    }
    return false;
}

fn startPreparePrompt(
    self: *Loop,
    reply: Reply,
    agent: *Node,
    text: []const u8,
    submitted: []const attachments.PromptAttachment,
    audio: ?content.Audio,
    medium: protocol.PromptMedium,
    interrupt_now: bool,
) void {
    const core = self.core;
    if (self.tree.refusal(null, agent.number, .{ .wakes = true }, self.limits())) |refused| {
        core.gpa.free(text);
        return switch (refused) {
            .stopping => self.fail(reply, .refused),
            .agent_limit => self.failMessage(reply, .refused, "maximum active agents reached"),
            .itself, .not_below => unreachable,
        };
    }
    if (self.selectionOf(agent).isNone()) {
        core.gpa.free(text);
        return self.fail(reply, .no_model);
    }
    if (audio != null and !core.hasTranscriptionModel()) {
        core.gpa.free(text);
        const msg = if (core.status.inner.transcription_model == .disabled)
            "transcription is disabled"
        else
            "no transcription model is available";
        return self.failMessage(reply, .no_model, msg);
    }
    if (self.prepare_workers >= max_prepare_workers or
        (audio != null and self.transcribe_workers >= max_transcribe_workers))
    {
        core.gpa.free(text);
        return self.fail(reply, .busy);
    }
    const task = createPreparePromptTask(
        core,
        agent,
        reply,
        text,
        submitted,
        audio,
        medium,
        interrupt_now,
        &self.prepare_abort,
    ) catch |err| {
        core.gpa.free(text);
        return switch (err) {
            error.OutOfMemory, error.PlaceUnavailable => self.fail(reply, .busy),
            error.InvalidMediaType => self.failMessage(reply, .invalid, "unsupported audio media type"),
            error.EmptyAudio => self.failMessage(reply, .invalid, "audio data is empty"),
            error.TooLarge => self.failMessage(reply, .invalid, "audio exceeds maximum size"),
            error.InvalidBase64 => self.failMessage(reply, .invalid, "invalid base64 audio data"),
        };
    };
    self.workers.start(core.io, Core.runPreparePrompt, .{ core, task }) catch {
        task.deinit(core.gpa);
        return self.fail(reply, .busy);
    };
    self.prepare_workers += 1;
    if (audio != null) self.transcribe_workers += 1;
}

fn answerMcpServerOptions(self: *Loop, reply: Reply) ActionRun {
    const core = self.core;
    const dyn = core.currentRegistry().dynamic orelse return .unknown;
    const list_sources = dyn.sources orelse return .unknown;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = list_sources(dyn.ctx, arena) catch return .busy;
    const result: actions.OptionsResult = blk: {
        if (listed.len == 0) break :blk .{};
        if (listed.len == 1) {
            const opts = arena.alloc(actions.ParamOption, 1) catch return .busy;
            const quoted = std.json.Stringify.valueAlloc(arena, listed[0].name, .{}) catch return .busy;
            opts[0] = .{
                .label = listed[0].name,
                .detail = listed[0].detail,
                .value = .{ .text = quoted },
            };
            break :blk .{ .options = opts, .selected = &.{0} };
        }
        const opts = arena.alloc(actions.ParamOption, listed.len + 1) catch return .busy;
        opts[0] = .{
            .label = "All servers",
            .value = .{ .text = "\"\"" },
        };
        for (listed, opts[1..]) |src, *dst| {
            const quoted = std.json.Stringify.valueAlloc(arena, src.name, .{}) catch return .busy;
            dst.* = .{
                .label = src.name,
                .detail = src.detail,
                .value = .{ .text = quoted },
            };
        }
        break :blk .{ .options = opts, .selected = &.{0} };
    };
    const owned_result = deep.dupe(core.gpa, result) catch return .busy;
    self.answer(reply, .{ .action_options = owned_result });
    return .pending;
}

/// Sends the action `action_name` to the UI `serial`, or delivers an error
/// when it cannot run there.
fn dispatchUiAction(
    self: *Loop,
    call: u32,
    serial: u32,
    ui_name: []const u8,
    action_name: []const u8,
    args_json: []const u8,
    handler: ?Core.UiResultHandler,
) void {
    const gpa = self.core.gpa;
    const detached: Core.UiResult = .{ .call = call, .ui = serial, .name = ui_name, .outcome = .{ .err = "detached" } };
    const index = self.clients.uiIndex(serial) orelse return self.deliverUiResult(handler, detached);
    const ui = self.clients.uis.items[index];
    if (!std.mem.eql(u8, ui.name, ui_name) or !ui.hasAction(action_name)) {
        return self.deliverUiResult(handler, detached);
    }
    if (self.tree.stopping) return self.deliverUiResult(handler, withError(detached, "the core stopped"));
    if (self.open_actions.items.len >= max_open_actions) {
        return self.deliverUiResult(handler, withError(detached, "busy"));
    }
    const no_memory = withError(detached, "out of memory");
    const owned_ui = gpa.dupe(u8, ui_name) catch return self.deliverUiResult(handler, no_memory);
    const owned_name = gpa.dupe(u8, action_name) catch {
        gpa.free(owned_ui);
        return self.deliverUiResult(handler, no_memory);
    };
    const owned_args = gpa.dupe(u8, args_json) catch {
        gpa.free(owned_ui);
        gpa.free(owned_name);
        return self.deliverUiResult(handler, no_memory);
    };
    const id = self.next_action;
    const open: OpenAction = .{ .id = id, .call = call, .serial = serial, .ui = owned_ui, .handler = handler };
    self.open_actions.append(gpa, open) catch {
        gpa.free(owned_ui);
        gpa.free(owned_name);
        gpa.free(owned_args);
        return self.deliverUiResult(handler, no_memory);
    };
    self.next_action +%= 1;
    ui.peer.send(.{ .action_run = .{ .id = id, .name = owned_name, .args = .{ .text = owned_args } } }, .exempt);
}

fn withError(result: Core.UiResult, message: []const u8) Core.UiResult {
    var copy = result;
    copy.outcome = .{ .err = message };
    return copy;
}

fn deliverUiResult(self: *Loop, handler: ?Core.UiResultHandler, result: Core.UiResult) void {
    const to = handler orelse return;
    to.deliver(to.ctx, result, self.core.endedDelivery()) catch return self.sendNotice(.err, "out of memory");
    self.deliveries += 1;
}

fn openActionIndex(self: *const Loop, id: u32) ?usize {
    for (self.open_actions.items, 0..) |open, index| if (open.id == id) return index;
    return null;
}

/// Ends the open action at `index` with `outcome`.
fn finishUiAction(self: *Loop, index: usize, outcome: Core.UiResult.Outcome) void {
    const open = self.open_actions.orderedRemove(index);
    defer self.core.gpa.free(open.ui);
    self.deliverUiResult(open.handler, .{ .call = open.call, .ui = open.serial, .name = open.ui, .outcome = outcome });
}

/// Sends `action_cancel` for each open action of `call` and removes them.
fn cancelUiAction(self: *Loop, call: u32) void {
    var index: usize = 0;
    while (index < self.open_actions.items.len) {
        const open = self.open_actions.items[index];
        if (open.call != call) {
            index += 1;
            continue;
        }
        _ = self.open_actions.orderedRemove(index);
        self.core.gpa.free(open.ui);
        const ui = self.clients.uiIndex(open.serial) orelse continue;
        self.clients.uis.items[ui].peer.send(.{ .action_cancel = open.id }, .exempt);
    }
}

/// Fails the open actions of the UIs that are not attached anymore, or
/// all of them when `all` is set.
fn failUiActions(self: *Loop, all: bool) void {
    var index: usize = 0;
    while (index < self.open_actions.items.len) {
        const open = self.open_actions.items[index];
        if (all) {
            if (self.clients.uiIndex(open.serial)) |ui| {
                self.clients.uis.items[ui].peer.send(.{ .action_cancel = open.id }, .exempt);
            }
            self.finishUiAction(index, .{ .err = "the core stopped" });
        } else if (self.clients.uiIndex(open.serial) == null) {
            self.finishUiAction(index, .{ .err = "detached" });
        } else {
            index += 1;
        }
    }
}

fn syncAttachedUis(self: *Loop) void {
    self.failUiActions(false);
    const gpa = self.core.gpa;
    const uis = self.clients.uis.items;
    const borrowed = gpa.alloc(Core.AttachedUi, uis.len) catch return;
    defer gpa.free(borrowed);
    for (uis, borrowed) |ui, *entry| {
        entry.* = .{ .serial = ui.peer.serial, .name = ui.name, .actions = ui.actions, .accept = ui.accept };
    }
    self.core.setAttachedUis(deep.dupe(gpa, borrowed) catch return);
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
        .action_run,
        .action_options,
        .dialog_reply,
        .action_reply,
        .surface_view,
        => if (!self.clients.isAttached(incoming.from)) {
            request.deinit(self.core.gpa);
            return self.fail(reply, .not_attached);
        },
        .restart, .stop => {
            if (self.clients.isPending(incoming.from)) return self.fail(reply, .busy);
            if (self.isRestarting()) {
                return self.fail(reply, .busy);
            }
        },
        else => {},
    }

    switch (request.method) {
        .attach => |ui| self.attach(reply, ui),
        .restart => |req| self.handleRestart(reply, req),
        .detach => self.detach(reply),
        .subscribe => |sub| {
            defer deep.deinit(self.core.gpa, sub);
            self.subscribe(reply, sub);
        },
        .unsubscribe => |given| {
            defer deep.deinit(self.core.gpa, given);
            const agent = if (given) |id|
                (self.agentWith(id) orelse return self.fail(reply, .unknown_agent)).id
            else
                null;
            self.clients.unsubscribe(self.core.gpa, reply.to.serial, agent);
            self.answer(reply, .unsubscribe);
        },
        .replay => |*req| {
            defer deep.deinit(self.core.gpa, req.*);
            self.handleReplay(reply, req);
        },
        .search => |req| {
            defer deep.deinit(self.core.gpa, req);
            self.startSearch(reply, req);
        },
        .status => |req| {
            defer deep.deinit(self.core.gpa, req);
            self.status(reply, req);
        },
        .stop => {
            self.answer(reply, .stop);
            self.clients.removeUi(self.core.gpa, reply.to.serial);
            self.clearClientSurfaceViews(reply.to.serial);
            self.syncAttachedUis();
            self.clients.unsubscribeAll(self.core.gpa, reply.to.serial);
            self.stop();
            self.core.end();
        },
        .action_run => |action| {
            defer deep.deinit(self.core.gpa, action);
            const agent = self.agentWith(action.agent) orelse return self.fail(reply, .unknown_agent);
            if (action.surface.len > 0 and !self.surfaceAllowsAction(action.surface, action.name)) {
                return self.fail(reply, .unknown_action);
            }
            const ui_name = self.clients.uiName(reply.to.serial);
            switch (self.runNamedAction(
                agent,
                .{ .client = .{ .serial = reply.to.serial, .ui_name = ui_name, .surface = action.surface } },
                action.name,
                action.call_id,
                action.args.text,
                reply,
            )) {
                .ran => self.answer(reply, .{ .action_run = .{} }),
                .pending => {},
                .busy => self.fail(reply, .busy),
                .invalid => self.fail(reply, .invalid),
                .unknown => self.fail(reply, .unknown_action),
            }
        },
        .content_read => |req| {
            defer deep.deinit(self.core.gpa, req);
            self.readContent(reply, req.id, req.options.text);
        },
        .action_options => |req| {
            defer deep.deinit(self.core.gpa, req);
            const agent = self.agentWith(req.agent) orelse return self.fail(reply, .unknown_agent);
            const ui_name = self.clients.uiName(reply.to.serial);
            switch (self.runActionOptions(
                agent,
                reply.to.serial,
                ui_name,
                req.name,
                req.param,
                req.args.text,
                reply,
            )) {
                .pending => {},
                .busy => self.fail(reply, .busy),
                .invalid => self.fail(reply, .invalid),
                .ran, .unknown => self.fail(reply, .unknown_action),
            }
        },
        .action_reply => |action_reply| {
            defer deep.deinit(self.core.gpa, action_reply);
            const index = self.openActionIndex(action_reply.id) orelse return self.fail(reply, .unknown_action);
            if (self.open_actions.items[index].serial != reply.to.serial) return self.fail(reply, .unknown_action);
            self.answer(reply, .action_reply);
            self.finishUiAction(index, if (action_reply.outcome) |outcome| switch (outcome) {
                .@"error" => |message| .{ .err = message },
                .result => |value| .{ .result = if (value.text.len == 0) "null" else value.text },
            } else .{ .result = "" });
        },
        .dialog_reply => |dialog_reply| {
            const index = self.open_dialogs.index(dialog_reply.id) orelse {
                dialog_reply.deinit(self.core.gpa);
                return self.fail(reply, .unknown_action);
            };
            const handler = self.closeDialog(index);
            self.answer(reply, .dialog_reply);
            self.send(.{ .dialog_closed = dialog_reply.id });
            self.deliver(handler, dialog_reply);
        },
        .job_stop => |id| {
            defer self.core.gpa.free(id);
            const num = parseTreeNumber(self.core.id, id) orelse return self.fail(reply, .invalid);
            switch (self.core.jobs.stopById(num)) {
                .not_found => return self.fail(reply, .unknown_job),
                .stopped, .not_running => self.answer(reply, .job_stop),
            }
        },
        .surface_remove => |id| {
            defer self.core.gpa.free(id);
            if (id.len == 0) return self.fail(reply, .invalid);
            const removed = self.core.removeSurfaceInPlace(id) catch return self.fail(reply, .busy);
            if (removed) {
                self.flushSurfaces();
                self.syncIdleCompress(self.rootAgent());
            }
            self.answer(reply, .surface_remove);
        },
        .surface_view => |req| {
            defer deep.deinit(self.core.gpa, req);
            if (req.surface.len == 0 or req.views.len > protocol.max_surface_views) {
                return self.fail(reply, .invalid);
            }
            for (req.views) |v| {
                if (!v.valid()) return self.fail(reply, .invalid);
            }
            const ui_name = self.clients.uiName(reply.to.serial) orelse return self.fail(reply, .not_attached);
            const changed = self.core.surfaces.setClientViews(
                reply.to.serial,
                ui_name,
                req.surface,
                req.views,
            ) catch return self.fail(reply, .busy);
            self.answer(reply, .surface_view);
            if (changed) self.queueSurfaceViewHook(req.surface);
        },
        .sandbox_run => {
            request.deinit(self.core.gpa);
            self.fail(reply, .unsupported);
        },
        .post => |sent| {
            defer deep.deinit(self.core.gpa, sent);
            self.sendPost(reply, sent);
        },
        .prompt_send => |prompt| {
            defer self.core.gpa.free(prompt.agent);
            defer if (prompt.audio) |audio| deep.deinit(self.core.gpa, audio);
            defer attachments.deinitSubmitted(self.core.gpa, prompt.attachments);
            if (attachments.validateSubmitted(prompt.text, prompt.attachments)) |reason| {
                self.core.gpa.free(prompt.text);
                return self.failMessage(reply, .invalid, reason);
            }
            const agent = self.agentWith(prompt.agent) orelse {
                self.core.gpa.free(prompt.text);
                return self.fail(reply, .unknown_agent);
            };
            if (prompt.audio != null or hasReferenceAttachment(prompt.attachments)) {
                self.startPreparePrompt(
                    reply,
                    agent,
                    prompt.text,
                    prompt.attachments,
                    prompt.audio,
                    prompt.medium,
                    prompt.interrupt,
                );
                return;
            }
            const converted = convertSubmittedImages(self.core.gpa, prompt.attachments) catch {
                self.core.gpa.free(prompt.text);
                return self.fail(reply, .busy);
            };
            const queued: provider.Prompt = .{
                .text = prompt.text,
                .occurrences = converted.occurrences,
                .payloads = converted.payloads,
                .medium = prompt.medium,
            };
            self.submit(reply, agent, queued, prompt.interrupt);
        },
        .interrupt => |id| {
            defer self.core.gpa.free(id);
            const agent = self.agentWith(id) orelse return self.fail(reply, .unknown_agent);
            agent.return_to = reply.to.serial;
            if (!self.interrupt(agent)) agent.return_to = null;
            self.answer(reply, .interrupt);
        },
        .agent_update => |upd| {
            defer deep.deinit(self.core.gpa, upd);
            self.updateAgent(reply, upd);
        },
    }
}

/// Whether a prompt runs or waits, or a job or a child agent runs. A new core
/// cannot go on with them.
fn busy(self: *Loop) bool {
    const jobs_run = self.core.jobs.running() > 0;
    return self.anyRuns() or self.rootAgent().queued.items.len > 0 or jobs_run or self.tree.busyChildren() > 0;
}

/// Whether the core is at a safe point to exec a replacement core.
/// Queued prompts and waiting events are flushed to the journal
/// right before exec and do not block the safe point.
fn atSafePoint(self: *const Loop) bool {
    return self.atRestartSafePoint(self.restart_forced);
}

fn atRestartSafePoint(self: *const Loop, all_jobs: bool) bool {
    if (!all_jobs and self.unsavedWorkRuns()) return false;
    return self.atSafePointWith(all_jobs) and self.warm_workers.idle() and
        (all_jobs or !self.core.jobs.preparationFailed());
}

/// Whether an agent works that a restart cannot resume, since it has no
/// journal on disk.
fn unsavedWorkRuns(self: *const Loop) bool {
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        if (agent.lifetime != .session and !agent.machine().quiescent()) return true;
    }
    return false;
}

fn atSafePointWith(self: *const Loop, all_jobs: bool) bool {
    const busy_jobs = if (all_jobs) self.core.jobs.running() else self.core.jobs.runningUnresumable();
    return !self.anyRuns() and
        busy_jobs == 0 and
        self.workers.idle() and
        self.functions == 0 and
        self.deliveries == 0 and
        self.clients.pending.items.len == 0;
}

fn shouldResumeAgent(agent: *const Node) bool {
    const session = switch (agent.session.state) {
        .owned => |s| s,
        .borrowed => return false,
    };
    const messages = session.history_state.inner.history.items(.message);
    if (messages.len == 0) return false;
    return switch (messages[messages.len - 1]) {
        .user, .post, .tool_result, .summary => true,
        .assistant => |said| said.tool_calls.len > 0,
    };
}

fn handleRestart(self: *Loop, reply: Reply, req: protocol.RestartRequest) void {
    switch (req.mode) {
        .cancel => {
            if (self.restart_forced) return self.fail(reply, .busy);
            if (self.restart_pending) {
                self.clearRestartState();
                self.broadcastUis(.{ .restart_pending = .none }, null);
            }
            self.answer(reply, .{ .restart = .cancelled });
            return;
        },
        .auto => {
            if (self.reloading) return self.fail(reply, .busy);
            if (!self.restart_pending and !self.isRestarting()) {
                if (self.core.reload != null) {
                    if (self.workers.start(self.core.io, Core.prepareReload, .{ self.core, reply })) {
                        self.reloading = true;
                        return;
                    } else |_| {}
                }
            }
            self.handleRestartExec(reply, false);
        },
        .force => self.handleRestartExec(reply, true),
    }
}

fn handleRestartExec(self: *Loop, reply: Reply, force: bool) void {
    if (self.core.restart == null) return self.fail(reply, .restart_failed);
    if (self.tree.stopping) return self.fail(reply, .busy);
    self.disarmCacheWarm();
    self.disarmIdleCompress();
    if (!force and !self.restart_forced) {
        self.core.jobs.setWatchSafeWait(true);
        self.core.jobs.prepare();
        if (self.core.jobs.preparationFailed()) {
            self.clearRestartState();
            self.sendNotice(.err, "cannot restart: a background job could not save its state");
            return self.fail(reply, .restart_failed);
        }
    }
    if (self.atRestartSafePoint(force or self.restart_forced)) {
        self.beginRestart(reply);
        return;
    }

    self.restart_pending = true;
    if (force) {
        self.forceForRestart();
    } else {
        self.tree.lockPointers();
        defer self.tree.unlockPointers();
        var all = self.tree.iterate();
        while (all.next()) |agent| {
            if (agent.lifetime == .session) self.advanceAgent(agent, .pause_for_restart);
        }
        self.maybeSignalRestartYield();
    }

    var reason_buf: [128]u8 = undefined;
    const state: std.meta.Tag(protocol.RestartPending) = if (self.restart_forced) .forcing else .waiting;
    const reason = self.formatRestartReason(&reason_buf);
    const copy = self.core.gpa.dupe(u8, reason) catch "";
    self.answer(reply, .{ .restart = .{ .pending = copy } });
    self.broadcastRestartPending(state, reason);
}

fn finishReload(self: *Loop, event: Core.ReloadReady) void {
    self.reloading = false;
    const reload = self.core.reload orelse {
        self.handleRestartExec(event.reply, false);
        return;
    };
    const ready = switch (event.outcome) {
        .needs_exec => {
            self.handleRestartExec(event.reply, false);
            return;
        },
        .ready => |value| value,
    };
    if (self.tree.stopping) {
        reload.discard(reload.ctx, ready.token);
        return self.fail(event.reply, .busy);
    }

    const core = self.core;
    self.failUiActions(true);
    const old_vars = core.currentVars();
    if (core.caller) |old_caller| if (old_caller.set_changed) |set| set(old_caller.ctx, null);
    if (old_vars) |vars| vars.setChanged(null);

    const converted: []const Surfaces.Listed = self.surfacesChangedBy(ready.registry.converters) catch blk: {
        self.lose(self.rootAgent(), .surface_updated);
        break :blk &.{};
    };
    defer core.gpa.free(converted);
    core.setRegistry(ready.registry);
    core.converter_pool.clearCache();
    const next_vars = ready.vars orelse &core.owned_vars;
    if (old_vars) |prev| if (prev != next_vars) {
        // ziglint-ignore: Z026
        next_vars.mergePersistedFrom(prev) catch {};
    };
    _ = core.swapVars(next_vars);
    core.caller = ready.caller;
    if (core.caller) |next_caller| if (next_caller.set_changed) |set| {
        set(next_caller.ctx, .{ .ctx = core, .notify = Core.actionsChanged });
    };
    next_vars.setChanged(.{ .ctx = core, .notify = Core.published });
    self.flushVars(self.rootAgent());
    core.setSettings(ready.compaction, ready.limits, ready.lua, ready.transcription) catch {
        self.sendNotice(.err, "cannot apply reloaded settings: out of memory");
    };
    self.disarmIdleLimit();
    self.disarmCacheWarm();
    switch (self.rootAgent().session.state) {
        .owned => |session| session.clearLastPrompt(),
        .borrowed => {},
    }
    core.invalidatePlaces(ready.first_place);
    reload.activate(reload.ctx, ready.token);
    self.has_retired_reload = true;

    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.session.isOwned() and !agent.isActive() and !agent.compacting and self.moving != agent) {
            _ = ensureFreshPlace(agent);
        }
    }

    for (ready.notices) |notice| {
        const copy = notice.content.dupe(self.core.gpa) catch {
            self.lose(self.rootAgent(), .notice);
            continue;
        };
        self.send(.{ .notice = .{ .kind = notice.kind, .content = copy } });
    }
    if (self.refreshCustomActions()) {
        all = self.tree.iterate();
        while (all.next()) |agent| self.sendActions(agent);
    }
    if (self.refreshAttachmentProviders()) {
        if (deep.dupe(core.gpa, self.attachment_providers)) |list| {
            self.send(.{ .attachment_providers = list });
        } else |_| self.lose(self.rootAgent(), .actions);
    }
    if (Vars.diff(core.gpa, old_vars, core.currentVars())) |changed| {
        if (changed.len > 0) self.send(.{ .vars = .{ .text = changed } }) else core.gpa.free(changed);
    } else |_| {}

    self.reloadContent();
    for (converted) |item| {
        defer core.gpa.free(item.content_ids);
        self.sendSurface(item.surface, item.content_ids);
    }
    self.publish();
    self.refreshAttachedUis();
    if (self.holdForSessionStart()) self.runSessionStartHooks(.reload);
    self.answer(event.reply, .{ .restart = .reloaded });
}

fn ensureFreshPlace(agent: *Node) bool {
    const session = switch (agent.session.state) {
        .owned => |s| s,
        .borrowed => return false,
    };
    if (!session.place.isStale()) return true;
    session.refreshPlace() catch return false;
    return !session.place.isStale();
}

fn maybeReclaimReload(self: *Loop) void {
    if (!self.atSafePointWith(true) or !self.quiescent_workers.idle() or !self.core.converter_pool.idle()) return;
    const caller_idle = if (self.core.caller) |caller|
        if (caller.idle) |is_idle| is_idle(caller.ctx) else true
    else
        true;
    if (caller_idle) {
        if (self.core.currentRegistry().dynamic) |dyn| {
            if (dyn.reclaim) |reclaim_dyn| reclaim_dyn(dyn.ctx);
        }
    }
    if (!self.has_retired_reload) return;
    const reload = self.core.reload orelse {
        self.has_retired_reload = false;
        return;
    };
    const reclaim = reload.reclaim orelse {
        self.has_retired_reload = false;
        return;
    };
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const session = switch (agent.session.state) {
            .owned => |s| s,
            .borrowed => return,
        };
        if (!ensureFreshPlace(agent)) return;
        session.pruneStaleLeft();
        assert(!session.place.isStale());
    }
    if (reclaim(reload.ctx)) self.has_retired_reload = false;
}

fn refreshAttachedUis(self: *Loop) void {
    const core = self.core;
    const gpa = core.gpa;
    self.clients.uis.lockPointers();
    defer self.clients.uis.unlockPointers();
    for (self.clients.uis.items) |ui| {
        if (ui.raw_options.len == 0 and ui.actions.len == 0) continue;
        const task = Core.UiReload.create(
            gpa,
            ui.peer.serial,
            ui.name,
            ui.raw_options,
            ui.accept,
            ui.option_maps,
        ) catch continue;
        if (self.workers.start(core.io, Core.runUiReload, .{ core, task })) |_| {} else |_| {
            task.deinit(gpa);
        }
    }
}

fn finishUiReload(self: *Loop, reloaded: Core.UiReloaded) void {
    const gpa = self.core.gpa;
    if (reloaded.options.len == 0 and reloaded.notices.len == 0) return;
    for (self.clients.uis.items) |ui| {
        if (ui.peer.serial != reloaded.serial) continue;
        if (reloaded.options.len > 0) {
            if (gpa.dupe(u8, reloaded.options)) |copy| {
                ui.peer.send(.{ .ui_options = .{ .text = copy } }, .exempt);
            } else |_| ui.peer.lose(.ui_options);
        }
        for (reloaded.notices) |notice| {
            if (tools.content.negotiateBundle(gpa, notice.content, ui.accept)) |bundle| {
                ui.peer.send(.{ .notice = self.stamped(.{ .kind = notice.kind, .content = bundle }) }, .exempt);
            } else |_| ui.peer.lose(.notice);
        }
        return;
    }
}

fn forceForRestart(self: *Loop) void {
    const core = self.core;
    const gpa = core.gpa;
    const root = self.rootAgent();
    const jobs_run = core.jobs.running() > 0;
    if (root.isActive() or root.queued.items.len > 0 or wakingEvents(root) > 0 or
        self.hasPersistentBusyChildren() or jobs_run)
    {
        root.resume_on_restart = true;
    }
    self.restart_forced = true;
    core.jobs.setWatchSafeWait(false);
    self.cancelDialogs();
    self.failUiActions(true);
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        for (status_guard.value.sessions.items) |session| {
            session.restart_interrupted.store(true, .release);
            session.abort.set(core.io);
        }
    }
    core.jobs.stopAll();
    {
        self.tree.lockPointers();
        defer self.tree.unlockPointers();
        var all = self.tree.iterate();
        while (all.next()) |agent| {
            if (agent.lifetime == .session and
                (agent.isActive() or agent.queued.items.len > 0 or wakingEvents(agent) > 0))
            {
                agent.resume_on_restart = true;
            }
            if (agent.stop_reason) |old| gpa.free(old);
            agent.stop_reason = gpa.dupe(u8, Session.restart_aborted) catch null;
            if (agent.session.isOwned()) {
                self.advanceAgent(agent, .pause_for_restart);
                self.advanceAgent(agent, .{ .interrupt = .stop });
            } else {
                setFact(agent, .pause_for_restart);
                agent.pending_interrupt = .stop;
            }
        }
    }
}

fn maybeSignalRestartYield(self: *Loop) void {
    if (!self.restart_pending or self.restart_forced or self.isRestarting() or self.tree.stopping) return;
    if (self.anyRuns() or self.unsavedWorkRuns()) return;
    if (self.core.jobs.runningNonYieldable() > 0) return;
    self.core.jobs.setRestartYield(true);
}

fn tryPendingRestart(self: *Loop) void {
    if (!self.restart_pending or self.isRestarting() or self.tree.stopping) return;
    if (!self.restart_forced and self.core.jobs.preparationFailed()) {
        self.clearRestartState();
        self.broadcastUis(.{ .restart_pending = .none }, null);
        return self.sendNotice(.err, "cannot restart: a job failed to save its next step");
    }
    if (!self.atSafePoint()) {
        self.maybeSignalRestartYield();
        var reason_buf: [128]u8 = undefined;
        const state: std.meta.Tag(protocol.RestartPending) = if (self.restart_forced) .forcing else .waiting;
        self.broadcastRestartPending(state, self.formatRestartReason(&reason_buf));
        return;
    }
    self.beginRestart(null);
}

fn beginRestart(self: *Loop, reply: ?Reply) void {
    self.core.jobs.setWatchSafeWait(false);
    self.core.jobs.setRestartYield(false);
    self.flushPendingForRestart() catch |err| {
        const had_pending = self.restart_broadcast_state != .none;
        self.clearRestartState();
        if (had_pending) self.broadcastUis(.{ .restart_pending = .none }, null);
        if (reply) |direct| self.fail(direct, .restart_failed);
        var buffer: [128]u8 = undefined;
        return self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
    };
    self.failUiActions(true);
    self.restart_pending = false;
    self.restart_broadcast_state = .none;
    self.restart_reason_len = 0;

    if (self.core.restart.?.pause) |pause| pause(self.core.restart.?.ctx);
    if (reply) |direct| {
        self.answer(direct, .{ .restart = .restarting });
        self.broadcastUis(.restarting, direct.to.serial);
        self.restarting_requester = direct.to.serial;
    } else {
        self.broadcastUis(.restarting, null);
        self.restarting_requester = null;
    }

    self.restarting_marks.clearRetainingCapacity();
    for (self.clients.uis.items) |ui| {
        self.restarting_marks.append(self.core.gpa, ui.peer.serial) catch continue;
        ui.peer.mark();
    }
    if (reply) |direct| {
        if (self.clients.uiIndex(direct.to.serial) == null) {
            if (self.restarting_marks.append(self.core.gpa, direct.to.serial)) |_| {
                direct.to.mark();
            } else |_| {}
        }
        self.clients.removeUi(self.core.gpa, direct.to.serial);
        self.syncAttachedUis();
        self.clients.unsubscribeAll(self.core.gpa, direct.to.serial);
    }
    if (self.restarting_marks.items.len == 0) {
        self.restarting_requester = null;
        self.restart();
    }
}

fn flushPendingForRestart(self: *Loop) !void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.machine().paused_for_restart) agent.resume_on_restart = true;
        if (agent.events.items.len == 0 and agent.queued.items.len == 0) continue;
        if (!self.load(agent)) return error.SessionUnavailable;
        const should_resume = agent.queued.items.len > 0 or wakingEvents(agent) > 0;
        const session = agent.session.require();
        {
            const guard = session.history_state.lock(self.core.io);
            defer guard.unlock(self.core.io);
            try restart_tw.check(.input);
            try guard.value.history.ensureUnusedCapacity(
                self.core.gpa,
                agent.queued.items.len + agent.events.items.len,
            );
        }
        try self.addEvents(agent);
        while (agent.queued.items.len > 0) {
            const queued = self.takeQueued(agent);
            try self.addQueued(agent, &queued);
        }
        if (should_resume) {
            agent.resume_on_restart = true;
            setFact(agent, .restored);
        }
        self.advanceAgent(agent, .input_dropped);
    }
}

fn formatRestartReason(self: *const Loop, buf: *[128]u8) []const u8 {
    if (self.restart_forced) return "";
    const blocking_jobs = self.core.jobs.runningUnresumable();
    const busy_turn = self.anyRuns();
    if (busy_turn and blocking_jobs == 0) return "end of step";
    if (blocking_jobs > 0) {
        return std.mem.print(buf, "{d} background {s}", .{
            blocking_jobs,
            if (blocking_jobs == 1) "job" else "jobs",
        }) catch "background jobs";
    }
    return "current operation";
}

fn restartPending(state: std.meta.Tag(protocol.RestartPending), reason: []const u8) protocol.RestartPending {
    return switch (state) {
        .none => .none,
        .waiting => .{ .waiting = reason },
        .forcing => .{ .forcing = reason },
    };
}

fn broadcastRestartPending(self: *Loop, state: std.meta.Tag(protocol.RestartPending), reason: []const u8) void {
    if (self.restart_broadcast_state == state and
        std.mem.eql(u8, self.restart_reason_buf[0..self.restart_reason_len], reason))
    {
        return;
    }
    const len = @min(reason.len, self.restart_reason_buf.len);
    @memcpy(self.restart_reason_buf[0..len], reason[0..len]);
    self.restart_reason_len = len;
    self.restart_broadcast_state = state;
    self.broadcastUis(.{ .restart_pending = restartPending(state, reason) }, null);
}

fn broadcastUis(self: *Loop, message: protocol.Message, except_serial: ?u32) void {
    const gpa = self.core.gpa;
    self.clients.uis.lockPointers();
    defer self.clients.uis.unlockPointers();
    for (self.clients.uis.items) |ui| {
        if (except_serial != null and ui.peer.serial == except_serial.?) continue;
        const copy = wire.own(protocol.Message, gpa, message) catch {
            ui.peer.lose(message);
            continue;
        };
        ui.peer.send(copy, .exempt);
    }
}

fn restart(self: *Loop) void {
    var buffer: [128]u8 = undefined;
    const replace = self.core.restart.?;
    if (!self.atSafePoint()) {
        replace.cancel(replace.ctx);
        self.clearRestartState();
        return self.sendNotice(.err, "cannot restart: busy");
    }
    const current = self.selection();
    const model = if (current.model) |index| self.core.status.inner.full_names[index] else null;
    const has_file = if (self.core.root.journal) |journal| journal.hasFile() else false;
    const kept = if (self.core.recorded() and has_file) self.core.id else "";
    const restart_id = if (kept.len > 0) self.recordRestartJournals() catch |err| {
        replace.cancel(replace.ctx);
        self.clearRestartState();
        return self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
    } else null;
    self.disarmCacheWarm();
    self.disarmIdleCompress();
    self.disarmWorkTimer();
    self.disarmIdleLimit();
    const grace_running = self.quiescent_grace.cancel != null;
    self.disarmQuiescentGrace();
    self.warm_workers.await(self.core.io);
    self.idle_group.cancel(self.core.io);
    const err = replace.run(replace.ctx, kept, model, current.wanted, restart_id);
    self.syncWorkTimer();
    if (grace_running) self.armQuiescentGrace();
    self.clearRestartState();
    self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
}

pub const restart_tw = tripwire.Module(
    enum { input, snapshot, session, write },
    error{ OutOfMemory, AccessDenied, NoSpaceLeft },
);

fn recordRestartJournals(self: *Loop) !u64 {
    try self.flushPendingForRestart();
    self.flushAllVars();
    self.saveAllUsage();
    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var restart_id: u64 = undefined;
    self.core.io.random(std.mem.asBytes(&restart_id));
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.lifetime != .session) continue;
        _ = arena_state.reset(.{ .retain_with_limit = 64 * 1024 });
        try restart_tw.check(.snapshot);
        const jobs = try self.continuingJobs(arena_state.allocator(), agent);
        if (agent.parent() != null and !agent.resume_on_restart and jobs.len == 0) continue;
        try restart_tw.check(.session);
        if (!self.load(agent)) return error.SessionUnavailable;
        agent.flushRecords();
        const session = switch (agent.session.state) {
            .owned => |owned| owned,
            .borrowed => return error.SessionUnavailable,
        };
        if (session.unrecorded.load(.acquire)) return error.SessionUnavailable;
        const journal = session.journal orelse return error.SessionUnavailable;
        try restart_tw.check(.write);
        try journal.restart(agent.resume_on_restart, restart_id, jobs);
    }
    return restart_id;
}

/// The jobs of `agent` in a continue step, for its restart record.
fn continuingJobs(self: *Loop, arena: Allocator, agent: *const Node) Allocator.Error![]const Journal.Restart.Job {
    if (self.restart_forced) return &.{};
    const listed = try self.core.jobs.continuing(arena, agent.id);
    const jobs = try arena.alloc(Journal.Restart.Job, listed.len);
    for (listed, jobs) |job, *out| out.* = .{
        .id = job.id,
        .tool = job.tool,
        .label = job.label,
        .call_id = job.call_id,
        .parent_id = job.parent_id,
        .script = job.script,
        .args_json = job.args_json,
        .state = job.state,
        .output = job.output,
    };
    return jobs;
}

/// Ends a restart that does not happen. Agents that paused for it continue.
fn clearRestartState(self: *Loop) void {
    self.restart_pending = false;
    self.restart_forced = false;
    self.restart_broadcast_state = .none;
    self.restart_reason_len = 0;
    self.core.jobs.setWatchSafeWait(false);
    self.core.jobs.setRestartYield(false);
    self.core.jobs.cancelPreparation();
    {
        const status_guard = self.core.status.lock(self.core.io);
        defer status_guard.unlock(self.core.io);
        for (status_guard.value.sessions.items) |session| session.restart_interrupted.store(false, .release);
    }
    self.wakeHeld();
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const was_flushed = agent.machine().resume_pending;
        agent.resume_on_restart = false;
        self.advanceAgent(agent, .unpause);
        if (was_flushed) self.advanceAgent(agent, .{ .resume_turn = true });
    }
    self.syncAllIdleCompress();
}

fn selection(self: *Loop) Core.Selection {
    return self.core.selectionOf(&self.core.root);
}

/// The selection of `agent`. An agent that does not run has that of its
/// nearest ancestor that runs, as its next turn would.
fn selectionOf(self: *Loop, agent: *const Node) Core.Selection {
    var at: ?*const Node = agent;
    while (at) |node| : (at = node.parent()) {
        if (self.core.selectionWith(node.id)) |selected| return selected;
    }
    return self.selection();
}

fn selectionUsable(self: *Loop, agent: *const Node) bool {
    const index = self.selectionOf(agent).model orelse return false;
    return self.core.usable(&self.core.status.inner.models[index]);
}

fn selectable(self: *Loop, index: usize) bool {
    return self.core.usable(&self.core.status.inner.models[index]);
}

fn replaceModels(
    self: *Loop,
    entries: []const models.Entry,
    full_names: []const []const u8,
    fallback: []const u8,
) void {
    const core = self.core;
    if (entries.len > std.math.maxInt(u16)) return self.sendNotice(.err, "the new list has too many models");
    const old_name, const kept, const selected = swap: {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        const state = status_guard.value;
        const given = if (models.indexOf(entries, fallback)) |at| if (core.usable(&entries[at])) at else null else null;
        const usable = given orelse for (entries, 0..) |*entry, at| {
            if (core.usable(entry)) break at;
        } else null;
        const root_name = nameOf(state, core.root.selection);
        const kept = keptIndex(core, entries, full_names, root_name);
        const root_index = kept orelse usable;
        if (root_index == null) {
            const had_usable = if (core.root.selection.model) |index| core.usable(&state.models[index]) else false;
            if (had_usable) break :swap .{ root_name, kept, null };
            for (state.sessions.items) |session| {
                session.selection = .{
                    .model = null,
                    .level = session.selection.wanted,
                    .wanted = session.selection.wanted,
                };
            }
            state.models = entries;
            state.full_names = full_names;
            break :swap .{ root_name, kept, core.root.selection };
        }
        for (state.sessions.items) |session| {
            const now = session.selection;
            const at = keptIndex(core, entries, full_names, nameOf(state, now)) orelse usable orelse root_index.?;
            session.selection = .{
                .model = @intCast(at),
                .level = models.clamp(&entries[at], now.wanted),
                .wanted = now.wanted,
            };
        }
        state.models = entries;
        state.full_names = full_names;
        break :swap .{ root_name, kept, core.root.selection };
    };
    const now = selected orelse return self.sendNotice(.err, "the new list of models has none that can be used");
    self.disarmCacheWarm();
    if (kept == null and old_name.len > 0) {
        var buffer: [512]u8 = undefined;
        const text = if (now.model) |index|
            std.mem.print(
                &buffer,
                "the model {s} is not known any more; using {s}",
                .{ old_name, full_names[index] },
            ) catch "the model is not known any more"
        else
            std.mem.print(&buffer, "the model {s} is not known any more", .{old_name}) catch
                "the model is not known any more";
        self.sendNotice(.err, text);
    }
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| self.lose(self.rootAgent(), .models);
    {
        self.tree.lockPointers();
        defer self.tree.unlockPointers();
        var all = self.tree.iterate();
        while (all.next()) |each| {
            if (self.core.selectionWith(each.id)) |sel| self.announce(each.id, sel);
            const report = self.core.usageReport(each.id) orelse continue;
            self.clients.sendToAgent(self.core.gpa, each.id, .{ .usage = report });
        }
    }
    self.wakeHeld();
    self.publish();
}

/// The full name of the model of `selected`, or empty for none.
fn nameOf(state: *const Core.StatusState, selected: Core.Selection) []const u8 {
    return if (selected.model) |index| state.full_names[index] else "";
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

/// Copies the latest working directory onto `agent` and notifies UIs.
fn syncCwd(self: *Loop, agent: *Node) void {
    self.refreshCwd(agent);
    self.sendAgent(agent);
    if (agent.parent() == null) self.sendSession();
}

fn refreshCwd(self: *Loop, agent: *Node) void {
    const gpa = self.core.gpa;
    const latest = (self.core.cwdOf(agent.id, gpa) catch return) orelse return;
    gpa.free(agent.cwd);
    agent.cwd = latest;
}

/// Copies the latest session title onto `agent`, broadcasts `agent_updated`,
/// and flushes the title to the journal if the loop currently holds the session.
fn syncTitle(self: *Loop, agent: *Node) void {
    self.refreshTitle(agent);
    self.sendAgent(agent);
}

fn refreshTitle(self: *Loop, agent: *Node) void {
    const gpa = self.core.gpa;
    const latest = (self.core.titleOf(agent.id, gpa) catch return) orelse return;
    gpa.free(agent.title);
    agent.title = latest;
    switch (agent.session.state) {
        .owned => |session| session.flushTitle(),
        .borrowed => {},
    }
}

/// Sends the changes of `agent`'s variables to its subscribers and saves the
/// persisted ones.
fn syncVars(self: *Loop, agent: *Node) void {
    if (self.core.agentVarChanges(self.core.gpa, agent.id)) |changed| {
        if (changed) |text| self.sendTo(agent, .{ .agent_vars = .{ .text = text } });
    } else |_| self.lose(agent, .agent_vars);
    self.flushVars(agent);
}

fn flushAllVars(self: *Loop) void {
    var all = self.tree.iterate();
    while (all.next()) |agent| self.flushVars(agent);
}

/// Writes `agent`'s pending persisted variables, unless a worker holds its
/// session. `restore` writes them then. Loads an unloaded session to write to
/// its file.
fn flushVars(self: *Loop, agent: *Node) void {
    const session = switch (agent.session.state) {
        .owned => |session| session,
        .borrowed => return,
    };
    if (session.isLoaded()) return session.flushVars();
    if (!session.vars.hasPersistedChanges()) return;
    if (self.load(agent)) self.unload_pending = true;
}

fn sendSelection(self: *Loop, agent: []const u8, selected: Core.Selection) void {
    const index = selected.model orelse return;
    const gpa = self.core.gpa;
    const entry = &self.core.status.inner.models[index];
    const id = gpa.dupe(u8, agent) catch return self.clients.lose(agent, .selection);
    const model = gpa.dupe(u8, self.core.status.inner.full_names[index]) catch {
        gpa.free(id);
        return self.clients.lose(agent, .selection);
    };
    const level = if (models.reasons(entry)) selected.level else null;
    self.send(.{ .selection = .{ .agent = id, .model = model, .level = level } });
}

fn announce(self: *Loop, agent: []const u8, selected: Core.Selection) void {
    self.sendSelection(agent, selected);
    const node = self.agentWith(agent) orelse return;
    self.sendAgent(node);
}

fn replayLiveState(self: *Loop, agent: *Node, stream: bool) void {
    const streaming = &agent.streaming;
    if (stream) {
        if (streaming.time) |time| self.send(.{ .reply_started = .{ .time = time } });
        if (streaming.thinking.items.len > 0) {
            self.sendCopy(self.rootAgent(), .thinking_delta, streaming.thinking.items);
        }
        if (streaming.text.items.len > 0) {
            self.sendCopy(self.rootAgent(), .text_delta, streaming.text.items);
        }
        streaming.calls.lockPointers();
        defer streaming.calls.unlockPointers();
        for (streaming.calls.items) |entry| {
            const shown = entry.message.tool_call;
            self.sendCopy(self.rootAgent(), .tool_call, shown);
            if (entry.progress) |text| {
                const prog: @FieldType(protocol.Message, "tool_progress") = .{
                    .call_id = shown.call_id,
                    .text = text,
                };
                self.sendCopy(self.rootAgent(), .tool_progress, prog);
            }
        }
    }
    {
        self.calls.running.lockPointers();
        defer self.calls.running.unlockPointers();
        for (self.calls.running.items) |call| {
            if (call.agent != agent) continue;
            const start: @FieldType(protocol.Message, "tool_started") = .{
                .call_id = call.id,
                .started_ms = call.started_ms,
                .actions = call.actions,
            };
            self.sendCopy(self.rootAgent(), .tool_started, start);
            if (!stream or call.output.items.len == 0) continue;
            const output: @FieldType(protocol.Message, "tool_output") = .{ .call_id = call.id, .text = call.tail() };
            self.sendCopy(self.rootAgent(), .tool_output, output);
        }
    }
    if (stream) self.replayJobOutputs(agent);
}

fn replayJobOutputs(self: *Loop, agent: *const Node) void {
    const gpa = self.core.gpa;
    var tail_arena: std.heap.ArenaAllocator = .init(gpa);
    defer tail_arena.deinit();
    const tails = self.core.jobs.runningOutputs(tail_arena.allocator(), agent.id, tools.max_output_bytes) catch &.{};
    for (tails) |entry| {
        if (entry.call_id.len == 0) continue;
        const call_id = gpa.dupe(u8, entry.call_id) catch {
            self.lose(self.rootAgent(), .tool_output);
            continue;
        };
        const text = gpa.print("{f}", .{std.unicode.fmtUtf8(entry.text)}) catch {
            gpa.free(call_id);
            self.lose(self.rootAgent(), .tool_output);
            continue;
        };
        self.send(.{ .tool_output = .{ .call_id = call_id, .text = text } });
    }
}

fn cannotReplay(self: *Loop, err: anyerror) void {
    var text: [128]u8 = undefined;
    self.sendNotice(.err, std.mem.print(&text, "cannot show the earlier conversation: {t}", .{err}) catch unreachable);
}

/// Answers after the ui_attach hooks ran. The messages for the UI that
/// come meanwhile follow the response.
fn attach(self: *Loop, reply: Reply, request: @FieldType(Request.Method, "attach")) void {
    const core = self.core;
    const gpa = core.gpa;
    const id = reply.id;
    const refused: ?protocol.Response.Error.Code = if (request.version != protocol.version)
        .incompatible
    else if (self.isRestarting())
        .busy
    else if (self.clients.isAttached(reply.to))
        .already_attached
    else
        null;
    if (refused) |code| {
        (Request{ .id = id, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, code);
    }
    const seq = self.clients.queueAttach(gpa, id, reply.to, request) catch {
        (Request{ .id = id, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, .busy);
    };
    if (request.options.text.len > 0 or request.actions.len > 0) {
        const hooks: Core.Attach = .{
            .seq = seq,
            .name = request.name,
            .options = request.options.text,
            .actions = request.actions,
            .accept = request.accept,
            .option_maps = request.option_maps,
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

fn sendJobs(self: *Loop, peer: Peer) void {
    const gpa = self.core.gpa;
    if (self.describeJobs(self.clients.acceptOf(peer.serial))) |list| {
        defer gpa.free(list);
        for (list) |job| self.send(.{ .job_started = job });
    } else |_| self.lose(self.rootAgent(), .job_started);
}

/// Sends the core's state to `ui`, which missed messages.
fn greet(self: *Loop, ui: Peer) void {
    self.sendJobs(ui);
    self.catchUpAll(ui);
    self.sendEvents(ui);
}

/// Sends `peer` the current state of each agent it subscribes to.
fn catchUpAll(self: *Loop, peer: Peer) void {
    self.clients.subscriptions.lockPointers();
    defer self.clients.subscriptions.unlockPointers();
    for (self.clients.subscriptions.items) |subscription| {
        if (subscription.isFor(peer.serial, null)) return self.catchUp(peer, null);
    }
    for (self.clients.subscriptions.items) |subscription| {
        if (subscription.peer.serial != peer.serial) continue;
        const agent = self.agentWith(subscription.agent orelse continue) orelse continue;
        self.catchUp(peer, agent);
    }
}

/// Sends queued notices and returned prompts matching `peer`'s subscriptions.
fn sendEvents(self: *Loop, peer: Peer) void {
    if (self.clients.returned) |ret| {
        const returned: @FieldType(protocol.Message, "prompts_returned") = .{
            .text = ret.text,
            .attachments = ret.items,
        };
        if (self.clients.isAttached(peer) and self.clients.onlyGets(.prompts_returned)) {
            self.clients.returned = null;
            self.send(.{ .prompts_returned = returned });
        } else self.sendCopy(self.rootAgent(), .prompts_returned, returned);
    }
    for (self.core.problems) |problem| {
        var notice = Notice.initPlain(self.core.gpa, problem.kind, problem.text) catch {
            self.lose(self.rootAgent(), .notice);
            continue;
        };
        notice.time = self.started_ms;
        self.send(.{ .notice = notice });
    }
    self.sendUnseenTo(peer, .subscribed);
}

/// Which of a client's subscriptions select the kept notices to send.
const UnseenScope = union(enum) {
    subscribed,
    every_agent,
    agent: []const u8,
};

/// Sends `peer` the kept notices about `scope`. Removes them if `peer` is a UI.
fn sendUnseenTo(self: *Loop, peer: Peer, scope: UnseenScope) void {
    if (!self.clients.onlyGets(.notice)) return;
    const gpa = self.core.gpa;
    const clears = self.clients.isAttached(peer);
    var unseen = self.clients.unseen;
    self.clients.unseen = .empty;
    defer unseen.deinit(gpa);
    for (unseen.items) |notice| {
        const matches = self.clients.selectsUnseen(peer.serial, scope, notice.agents);
        if (matches and clears) {
            self.send(.{ .notice = notice });
            continue;
        }
        if (matches) self.sendCopy(self.rootAgent(), .notice, notice);
        self.clients.keepUnseen(gpa, notice);
    }
}

/// Replies to a UI's attach with its options, then attaches it. No-op if it
/// is no longer pending.
fn finishAttach(self: *Loop, attached: Core.Attached) void {
    const gpa = self.core.gpa;
    const pending = self.clients.takeAttach(attached.seq) orelse return;
    self.clients.uis.ensureUnusedCapacity(gpa, 1) catch {
        pending.deinit(gpa);
        pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .busy } } } }, .exempt);
        return;
    };
    const reply: protocol.Attached = .{
        .options = .{ .text = gpa.dupe(u8, attached.options) catch "" },
        .snapshot = self.snapshot(pending.accept),
    };
    const outcome: protocol.Response.Outcome = .{ .result = .{ .attach = reply } };
    pending.peer.send(.{ .response = .{ .id = pending.id, .outcome = outcome } }, .exempt);
    for (attached.notes) |*note| note.time = self.clock();
    const notes: []const Notice = deep.dupe(gpa, attached.notes) catch &.{};
    self.clients.uis.appendAssumeCapacity(.{
        .peer = pending.peer,
        .name = pending.name,
        .accept = pending.accept,
        .actions = pending.actions,
        .raw_options = pending.raw_options,
        .option_maps = pending.option_maps,
        .notes = notes,
    });
    self.syncAttachedUis();
    if (self.restart_pending and self.restart_broadcast_state != .none) {
        if (gpa.dupe(u8, self.restart_reason_buf[0..self.restart_reason_len])) |copy| {
            pending.peer.send(.{ .restart_pending = restartPending(self.restart_broadcast_state, copy) }, .exempt);
        } else |_| pending.peer.lose(.restart_pending);
    }
    if (self.clients.isSubscriber(pending.peer.serial)) {
        if (self.clients.selected(pending.peer.serial, null).contains(.notice)) self.sendUiNotes(pending.peer);
        self.resendActionsTo(pending.peer);
    }
}

fn resendActionsTo(self: *Loop, peer: Peer) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (!self.clients.selects(peer.serial, agent.id, .actions)) continue;
        const before = self.clients.focus(peer, agent.id, .full);
        defer self.clients.unfocus(before);
        self.sendActions(agent);
    }
}

/// Sends `peer` the open dialogs, and the notices and returned prompts
/// that wait for it: the core's problems, those that no attached UI got, and
/// the notes of its attach. Sends the running jobs too unless `peer` is
/// attached. Sends only messages of `events`.
fn welcome(self: *Loop, peer: Peer, events: Clients.Events) void {
    const before = self.clients.focus(peer, null, events);
    defer self.clients.unfocus(before);
    {
        self.open_dialogs.open.lockPointers();
        defer self.open_dialogs.open.unlockPointers();
        for (self.open_dialogs.open.items) |open| {
            self.sendCopy(self.rootAgent(), .dialog_opened, open.dialog);
        }
    }
    if (!self.clients.isAttached(peer)) self.sendJobs(peer);
    self.sendEvents(peer);
    if (events.contains(.notice)) self.sendUiNotes(peer);
}

fn sendUiNotes(self: *Loop, peer: Peer) void {
    const gpa = self.core.gpa;
    const index = self.clients.uiIndex(peer.serial) orelse return;
    const ui = &self.clients.uis.items[index];
    const notes = ui.notes;
    ui.notes = &.{};
    defer deep.deinit(gpa, notes);
    const before = self.clients.focus(peer, null, .full);
    defer self.clients.unfocus(before);
    for (notes) |note| {
        const copy = deep.dupe(gpa, note) catch {
            self.lose(self.rootAgent(), .notice);
            continue;
        };
        self.send(.{ .notice = copy });
    }
}

/// A copy of the session for a UI. Empty when memory runs out, because
/// the attach must still get its answer.
fn describeSession(self: *Loop) protocol.Session {
    const gpa = self.core.gpa;
    const selected = self.selection();
    const entry: ?*const models.Entry = if (selected.model) |index| &self.core.status.inner.models[index] else null;
    const name = if (selected.model) |index| self.core.status.inner.full_names[index] else "";
    const model = gpa.dupe(u8, name) catch return .{ .model = "", .cwd = "" };
    const cwd = self.core.rootCwd(gpa) catch {
        gpa.free(model);
        return .{ .model = "", .cwd = "" };
    };
    const id = gpa.dupe(u8, self.core.id) catch "";
    return .{
        .id = id,
        .model = model,
        .level = if (entry) |known| if (models.reasons(known)) selected.level else null else null,
        .cwd = cwd,
        .models = self.choices() catch &.{},
        .vars = .{ .text = if (self.core.currentVars()) |vars| vars.snapshot(gpa) catch "" else "" },
    };
}

/// The models that can be selected, with their levels, in `gpa`.
fn choices(self: *Loop) Allocator.Error![]const protocol.Session.Choice {
    const gpa = self.core.gpa;
    const default_transcription = self.core.defaultTranscriptionModel();
    var list: std.ArrayList(protocol.Session.Choice) = .empty;
    errdefer {
        for (list.items) |choice| {
            gpa.free(choice.name);
            gpa.free(choice.levels);
        }
        list.deinit(gpa);
    }
    const state = &self.core.status.inner;
    for (state.models, 0..) |*entry, index| {
        const is_chat = self.selectable(index);
        const is_transcription = !is_chat and
            state.transcription_model != .disabled and
            self.core.usableTranscription(entry);
        if (!is_chat and !is_transcription) continue;
        var levels: std.ArrayList(protocol.Level) = .empty;
        defer levels.deinit(gpa);
        if (is_chat and models.reasons(entry)) {
            for (std.enums.values(protocol.Level)) |level| {
                if (entry.levels.get(level) != null) try levels.append(gpa, level);
            }
        }
        const name = try gpa.dupe(u8, state.full_names[index]);
        errdefer gpa.free(name);
        try list.append(gpa, .{
            .name = name,
            .kind = if (is_transcription) .transcription else .chat,
            .levels = try levels.toOwnedSlice(gpa),
            .cost = entry.cost,
            .default = is_transcription and index == default_transcription,
        });
    }
    return list.toOwnedSlice(gpa);
}

fn detach(self: *Loop, reply: Reply) void {
    const gpa = self.core.gpa;
    if (self.clients.pendingIndex(reply.to.serial)) |index| self.clients.dropAttach(gpa, index);
    self.clients.removeUi(gpa, reply.to.serial);
    while (self.requested.takeWaiter(gpa, reply.to.serial)) |waiter| self.fail(waiter.reply, .detached);
    self.clearClientSurfaceViews(reply.to.serial);
    if (self.clients.uis.items.len == 0) self.disarmCacheWarm();
    self.syncAttachedUis();
    self.clients.unsubscribeAll(gpa, reply.to.serial);
    reply.to.send(.{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } }, .exempt);
}

/// Whether the owner, or a client that is or was an attached UI, is connected.
fn hasOwnerOrUi(self: *const Loop) bool {
    return self.core.owner.load(.acquire) != Core.no_owner or self.clients.hasUiConnection();
}

/// Ends a core that ends alone, after its owner and its last UI, or its last
/// client, disconnected. Its runs stop, and the journal keeps the session.
fn endIfAlone(self: *Loop) void {
    if (!self.core.ends_alone or self.tree.stopping) return;
    self.stop();
    self.core.end();
}

/// Displays an event to the user and delivers it to the target agent.
fn deliverWake(self: *Loop, given: Core.Wake) void {
    const gpa = self.core.gpa;
    if (given.job_id != 0) {
        var removed: [16]u32 = undefined;
        for (self.core.jobs.markNotified(given.job_id, &removed)) |id| {
            if (gpa.print("{s}/{d}", .{ self.core.id, id })) |wire_id| {
                self.send(.{ .job_removed = wire_id });
            } else |_| self.lose(self.rootAgent(), .job_removed);
        }
    }
    const pending: PendingEvent = .{
        .post = given.post,
        .job = given.job_id != 0,
        .time = self.clock(),
        .ref = self.nextQueueRef(),
    };
    const target = if (given.agent) |id| target: {
        defer gpa.free(id);
        break :target self.agentWith(id) orelse return pending.deinit(gpa);
    } else self.rootAgent();
    self.deliverEvent(target, pending);
}

fn hasRunningJobs(self: *const Loop, agent: *const Node) bool {
    return agent.resuming_jobs or self.core.jobs.runningFor(agent.id) > 0;
}

/// Delivers `sent`'s post to each specified agent, or to none when any target
/// is unknown, stopping, or at the pending-post limit.
fn sendPost(self: *Loop, reply: Reply, sent: @FieldType(Request.Method, "post")) void {
    if (sent.agents.len == 0 or sent.agents.len > tools.agent.max_recipients) return self.fail(reply, .invalid);
    const has_data = sent.data.text.len > 0;
    if (sent.name.len == 0 and sent.text.len == 0 and !has_data) return self.fail(reply, .invalid);
    if (sent.name.len > 0 and !protocol.isPostName(sent.name)) return self.fail(reply, .invalid);
    if (sent.visibility != null and sent.text.len == 0) return self.fail(reply, .invalid);
    const visibility = sent.visibility orelse .both;
    const receives = sent.text.len > 0 and visibility != .user;
    if (sent.delivery != null and !receives) return self.fail(reply, .invalid);
    const delivery: protocol.PostDelivery = sent.delivery orelse if (receives) .queue else .@"defer";

    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const to = arena.alloc([]const u8, sent.agents.len) catch return self.fail(reply, .busy);
    for (sent.agents, 0..) |id, index| {
        const target = self.agentWith(id) orelse return self.fail(reply, .unknown_agent);
        if (containsId(to[0..index], target.id)) return self.fail(reply, .invalid);
        to[index] = target.id;
    }
    var sending: Core.Sending = .{
        .sender = null,
        .to = to,
        .payload = .{
            .name = sent.name,
            .text = sent.text,
            .data = if (has_data) sent.data.text else null,
            .visibility = visibility,
            .wake = delivery != .@"defer",
            .origin = .client,
        },
        .interrupt = delivery == .interrupt,
        .arena = arena,
    };
    self.deliverMessage(&sending);
    if (sending.failure != null) return self.fail(reply, .busy);
    self.answer(reply, .post);
}

/// The events that wait for `agent`, apart from job completions.
fn sentEvents(agent: *const Node) usize {
    var count: usize = 0;
    for (agent.events.items) |pending| {
        if (!pending.job) count += 1;
    }
    return count;
}

/// The waiting events for `agent` that may start a turn.
fn wakingEvents(agent: *const Node) u32 {
    var count: u32 = 0;
    for (agent.events.items) |pending| {
        if (pending.run_if_idle) count += 1;
    }
    return count;
}

/// Delivers `pending` to `agent`. Without `run_if_idle`, an idle agent
/// records the event in its history without starting a turn once holds clear.
fn deliverEvent(self: *Loop, agent: *Node, pending: PendingEvent) void {
    const gpa = self.core.gpa;
    if (self.tree.stopping) return pending.deinit(gpa);
    agent.events.append(gpa, pending) catch {
        pending.deinit(gpa);
        return self.sendNoticeTo(agent, .err, "Out of memory; an event was lost");
    };
    if (pending.run_if_idle) {
        self.advanceAgent(agent, .event_added);
        return self.announceQueue(agent);
    }
    self.flushQuietEvents(agent);
    self.announceQueue(agent);
    self.showState(agent);
}

/// Writes queued non-waking events to `agent`'s session when idle and unheld.
fn flushQuietEvents(self: *Loop, agent: *Node) void {
    if (self.tree.stopping or isBusy(agent) or self.holdsInput(agent)) return;
    if (agent.events.items.len == 0 or wakingEvents(agent) > 0) return;
    if (!self.load(agent)) return;
    self.addEvents(agent) catch {
        self.sendNoticeTo(agent, .err, "Out of memory; an event was lost");
        return;
    };
    if (agent.parent() != null and agent.machine().quiescent()) self.unload_pending = true;
    self.syncIdleCompress(agent);
}

fn containsId(list: []const []const u8, id: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, id)) return true;
    }
    return false;
}

/// The agent matching `id`: a canonical id, `<session id>/0`, or `/N`
/// shorthand for `<session id>/N` (`/0` for the root). Returns null when `id`
/// is empty.
fn resolveAgent(self: *Loop, id: []const u8) ?*Node {
    if (id.len == 0) return null;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (protocol.matchesAgentId(agent.id, id)) return agent;
    }
    return null;
}

fn containsNode(list: []const *Node, target: *const Node) bool {
    for (list) |item| {
        if (item == target) return true;
    }
    return false;
}

/// Whether `agent` is below `above` in the tree.
fn isBelow(agent: *const Node, above: *const Node) bool {
    return agent.loop.tree.isBelow(agent.number, above.number);
}

/// The reply of the current work of `agent`. Creates it for the first owner
/// or waiter.
fn replyOf(self: *Loop, agent: *Node) Allocator.Error!*Core.Reply {
    if (agent.reply) |reply| return reply;
    const reply = try Core.Reply.create(self.core.gpa, self.core.io, agent.id);
    agent.reply = reply;
    return reply;
}

fn collectTargets(self: *Loop, sender: ?*Node, sending: *Core.Sending) ?[]*Node {
    const arena = sending.arena;
    const out_of_memory = "not sent: out of memory";
    const targets = arena.alloc(*Node, sending.to.len) catch {
        sending.failure = out_of_memory;
        return null;
    };
    var count: usize = 0;
    var waking: u32 = 0;
    for (sending.to) |target_id| {
        const target = switch (self.checkRecipient(sender, target_id, sending)) {
            .target => |found| found,
            .refused => |reason| {
                sending.failure = arena.print(
                    "not sent to agent {s}: {s}",
                    .{ target_id, reason },
                ) catch out_of_memory;
                return null;
            },
        };
        if (containsNode(targets[0..count], target)) continue;
        const quiet = target.machine().quiescent() and
            !target.machine().waitsForPrompt() and
            !self.holdsInput(target);
        if (sending.payload.wake and target.parent() != null and quiet) waking += 1;
        targets[count] = target;
        count += 1;
    }
    if (self.limits().agents) |limit| {
        if (waking > 0 and self.tree.busyChildren() + waking > limit) {
            sending.failure = "not sent: maximum active agents reached";
            return null;
        }
    }
    return targets[0..count];
}

fn deliverMessage(self: *Loop, sending: *Core.Sending) void {
    defer sending.answered.set(self.core.io);
    const arena = sending.arena;
    const out_of_memory = "not sent: out of memory";
    if (self.tree.stopping) {
        sending.failure = "not sent: jig is stopping";
        return;
    }
    const sender: ?*Node = if (sending.sender) |id|
        self.agentWith(id) orelse {
            sending.failure = "not sent: the agent does not run any more";
            return;
        }
    else
        null;
    const targets = self.collectTargets(sender, sending) orelse return;
    const lines = arena.alloc(Core.Sending.Line, targets.len) catch {
        sending.failure = out_of_memory;
        return;
    };
    const posts = arena.alloc(Core.Post, targets.len) catch {
        sending.failure = out_of_memory;
        return;
    };
    for (targets, posts, lines, 0..) |target, *post, *line, index| {
        line.agent = arena.dupe(u8, target.id) catch {
            for (posts[0..index]) |copy| copy.deinit(self.core.gpa);
            sending.failure = out_of_memory;
            return;
        };
        post.* = self.preparePost(sender, target, sending.payload) catch {
            for (posts[0..index]) |copy| copy.deinit(self.core.gpa);
            sending.failure = out_of_memory;
            return;
        };
    }
    for (targets, posts, lines) |target, post, *line| {
        line.outcome = self.deliverTo(sender, target, post, sending);
    }
    sending.lines = lines;
}

const Recipient = union(enum) {
    target: *Node,
    refused: []const u8,
};

/// Checks that `sending` can reach agent `target_id` from `sender` (null for
/// the user) without delivering it.
fn checkRecipient(self: *Loop, sender: ?*Node, target_id: []const u8, sending: *const Core.Sending) Recipient {
    const arena = sending.arena;
    const target = self.resolveAgent(target_id) orelse return notSent("there is no agent {s}", arena, .{target_id});
    const sender_number: ?u32 = if (sender) |by| by.number else null;
    const how: agent_tree.Send = .{
        .wakes = sending.payload.wake,
        .interrupt = sending.interrupt,
        .allow_self = sending.allow_self,
    };
    if (self.tree.refusal(sender_number, target.number, how, self.limits())) |why| return switch (why) {
        .itself => notSent("agent {s} is this agent", arena, .{target.id}),
        .not_below => blk: {
            const by = sender orelse unreachable;
            break :blk notSent("not allowed: agent {s} is not below agent {s}", arena, .{ target.id, by.id });
        },
        .stopping => notSent("agent {s} is stopping", arena, .{target.id}),
        .agent_limit => .{ .refused = "maximum active agents reached" },
    };
    if (!target.machine().busy() and !self.load(target)) {
        return notSent("could not load agent {s}", arena, .{target.id});
    }
    if (sentEvents(target) >= Core.max_events) return .{ .refused = "the event list is full" };
    return .{ .target = target };
}

fn notSent(comptime format: []const u8, arena: Allocator, args: anytype) Recipient {
    return .{ .refused = arena.print(format, args) catch "out of memory" };
}

/// Sends the post of `sending` from `sender` (null for the user)
/// to the agent `target_id`.
fn sendOne(self: *Loop, sender: ?*Node, target_id: []const u8, sending: *const Core.Sending) Core.Sending.Outcome {
    const target = switch (self.checkRecipient(sender, target_id, sending)) {
        .target => |found| found,
        .refused => |reason| return .{ .failed = reason },
    };
    const post = self.preparePost(sender, target, sending.payload) catch return .{ .failed = "out of memory" };
    return self.deliverTo(sender, target, post, sending);
}

/// Copies `payload` into a post from `sender` and reserves room for it in
/// `target`'s events, so that delivering it cannot fail.
fn preparePost(self: *Loop, sender: ?*Node, target: *Node, payload: Core.Sending.Payload) Allocator.Error!Core.Post {
    assert(payload.origin != .agent or sender != null);
    const gpa = self.core.gpa;
    try deliver_tw.check(.post);
    const template: Core.Post = .{
        .name = payload.name,
        .text = payload.text,
        .result = payload.result,
        .data = payload.data,
        .visibility = payload.visibility,
        .origin = payload.origin,
    };
    var post = try template.dupe(gpa);
    errdefer post.deinit(gpa);
    if (payload.origin == .agent) if (sender) |by| {
        post.from = try gpa.dupe(u8, by.id);
    };
    try target.events.ensureUnusedCapacity(gpa, 1);
    return post;
}

/// Delivers `sending` to `target`, which `checkRecipient` accepted.
fn deliverTo(
    self: *Loop,
    sender: ?*Node,
    target: *Node,
    post: Core.Post,
    sending: *const Core.Sending,
) Core.Sending.Outcome {
    const was_quiescent = target.machine().quiescent();
    var outcome: Core.Sending.Outcome = .sent;
    const waits_for_prompt = target.machine().waitsForPrompt();
    if (sending.payload.wake and was_quiescent and (waits_for_prompt or self.holdsInput(target))) {
        outcome = .{ .held = waits_for_prompt };
    } else if (sending.payload.wake or !was_quiescent) {
        if (sender) |by| if (isBelow(target, by)) {
            outcome = .{ .below = !was_quiescent };
        };
    }

    self.deliverPost(target, post, sending.payload.wake, sending.interrupt);
    if (target.machine().quiescent()) self.finishWork(target);
    return outcome;
}

/// Delivers `post`, which `target` now owns.
fn deliverPost(self: *Loop, target: *Node, post: Core.Post, wake: bool, interrupt_now: bool) void {
    assert(!(wake or interrupt_now) or ((post.modelVisible())));
    const time = self.clock();
    target.events.appendAssumeCapacity(.{
        .post = post,
        .run_if_idle = wake,
        .time = time,
        .ref = self.nextQueueRef(),
    });
    if (wake) {
        self.advanceAgent(target, .event_added);
        self.announceQueue(target);
    } else {
        self.flushQuietEvents(target);
        self.announceQueue(target);
        self.showState(target);
    }
    if (interrupt_now) _ = self.steer(target);
}

fn nextQueueRef(self: *Loop) u32 {
    defer self.next_queue_ref +%= 1;
    return self.next_queue_ref;
}

/// Sends each message in the queue of `agent` that clients do not have yet.
/// Records a post that only the user receives at once, since it does not wait
/// for the model.
fn announceQueue(self: *Loop, agent: *Node) void {
    if (self.tree.stopping) return;
    for (agent.events.items) |*pending| {
        if (pending.announced or !pending.post.isShown()) continue;
        if (!pending.post.modelVisible() and pending.post.isShown()) {
            if (self.recordUserPost(agent, pending)) continue;
        }
        pending.announced = true;
        self.sendQueuedPost(agent, pending);
    }
    for (agent.queued.items) |*queued| {
        if (queued.announced) continue;
        queued.announced = true;
        self.sendQueuedPrompt(agent, queued);
    }
}

/// Sends every message that waits in the queue of `agent`.
fn sendQueue(self: *Loop, agent: *Node) void {
    for (agent.events.items) |*pending| {
        if (pending.recorded == null and pending.post.isShown()) self.sendQueuedPost(agent, pending);
    }
    for (agent.queued.items) |*queued| self.sendQueuedPrompt(agent, queued);
}

/// Records and sends a post while its agent works. Returns false when the
/// agent has no journal to record it in.
fn recordUserPost(self: *Loop, agent: *Node, pending: *PendingEvent) bool {
    if (pending.recorded != null) return true;
    const journal = agent.journalRecorder() orelse return false;
    pending.recorded = journal.appendPost(postEntry(pending.post, pending.time), pending.time) catch {
        agent.unrecorded.store(true, .release);
        self.sendNoticeTo(
            agent,
            .err,
            "cannot write the session file; the session is not recorded from here on",
        );
        return false;
    };
    self.sendRecordedPost(agent, pending, pending.recorded);
    return true;
}

fn postEntry(post: Core.Post, time: i64) Journal.Post {
    return .{
        .id = 0,
        .parent = null,
        .time = time,
        .name = post.name,
        .text = post.text,
        .result = post.result,
        .data = post.data,
        .visibility = post.visibility,
        .origin = post.origin,
        .from = post.from,
    };
}

fn sendQueuedPost(self: *Loop, agent: *Node, pending: *const PendingEvent) void {
    const post = pending.post;
    self.sendTo(agent, .{ .post = wire.own(@FieldType(protocol.Message, "post"), self.core.gpa, .{
        .queue_ref = pending.ref,
        .queued = true,
        .name = post.name,
        .text = if (post.result) |result| result.preview() else post.text,
        .result = if (post.result) |result| result.forUser() else null,
        .origin = post.origin,
        .from_agent = post.from,
    }) catch return self.lose(agent, .post) });
}

/// Sends a post that entered the transcript as the entry `id`. Leaves out the
/// content that clients have from the queued message.
fn sendRecordedPost(self: *Loop, agent: *Node, pending: *const PendingEvent, id: ?u32) void {
    const post = pending.post;
    if (!post.isShown()) return;
    if (pending.announced) return self.sendTo(agent, .{ .post = .{
        .id = id,
        .queue_ref = pending.ref,
        .time = pending.time,
    } });
    self.sendTo(agent, .{ .post = wire.own(@FieldType(protocol.Message, "post"), self.core.gpa, .{
        .id = id,
        .name = post.name,
        .text = if (post.result) |result| result.preview() else post.text,
        .result = if (post.result) |result| result.forUser() else null,
        .origin = post.origin,
        .from_agent = post.from,
        .time = pending.time,
    }) catch return self.lose(agent, .post) });
}

fn sendQueuedPrompt(self: *Loop, agent: *Node, queued: *const Queued) void {
    const copy = queued.prompt.dupe(self.core.gpa) catch return self.lose(agent, .user_message);
    self.sendTo(agent, .{ .user_message = .{
        .queue_ref = queued.ref,
        .queued = true,
        .text = copy.text,
        .occurrences = copy.occurrences,
        .payloads = copy.payloads,
    } });
}

/// Why `caller` may not run `kind` on `target`, or null when it may. A null
/// caller is the user, who is above every agent.
fn refusal(
    self: *Loop,
    arena: Allocator,
    caller: ?*const Node,
    target: *const Node,
    kind: Core.Operation.Kind,
) ?[]const u8 {
    const itself = if (caller) |by| by == target else false;
    if (kind == .wait and itself) return "an agent cannot wait on itself";
    const above: ?u32 = if (caller) |by| by.number else null;
    const below = self.tree.isBelow(target.number, above);
    const allowed = switch (kind) {
        .wait => below,
        .interrupt, .stop => itself or below,
    };
    if (allowed) return null;
    const by = caller.?;
    return arena.print("not allowed: agent {s} is not below agent {s}", .{ target.id, by.id }) catch "not allowed";
}

/// Runs a wait, interrupt or stop that another task asked for.
fn operate(self: *Loop, operation: *Core.Operation) void {
    defer operation.answered.set(self.core.io);
    const arena = operation.arena;
    const target_id = operation.target;
    if (self.tree.stopping) return refuse(operation, "jig is stopping");
    const caller: ?*Node = if (operation.caller) |id|
        self.agentWith(id) orelse return refuse(operation, "the agent does not run any more")
    else
        null;
    const target = self.resolveAgent(target_id) orelse
        return refuse(operation, arena.print("there is no agent {s}", .{target_id}) catch "there is no such agent");
    if (self.refusal(arena, caller, target, operation.kind)) |reason| return refuse(operation, reason);
    switch (operation.kind) {
        .wait => self.startWait(operation, target),
        .interrupt => {
            if (!isBusy(target)) {
                operation.text = arena.print("agent {s} has no turn", .{target.id}) catch "the agent has no turn";
                return;
            }
            if (operation.reason) |text| {
                const copy = self.core.gpa.dupe(u8, text) catch return refuse(operation, "out of memory");
                if (target.stop_reason) |old| self.core.gpa.free(old);
                target.stop_reason = copy;
            }
            operation.text = self.takePrompts(arena, target, "interrupted", target.id) catch
                return refuse(operation, "out of memory");
            _ = self.interrupt(target);
        },
        .stop => {
            operation.text = self.takePrompts(arena, target, "stopped", target.id) catch
                return refuse(operation, "out of memory");
            self.stopAgent(target);
        },
    }
}

fn refuse(operation: *Core.Operation, reason: []const u8) void {
    operation.text = reason;
    operation.is_error = true;
}

fn startWait(self: *Loop, operation: *Core.Operation, target: *Node) void {
    const arena = operation.arena;
    if (target.machine().quiescent()) {
        if (!self.load(target)) return refuse(operation, "cannot read the history of the agent");
        if (target.parent() != null) self.unload_pending = true;
        const outcome = workOutcome(self.core.gpa, target);
        defer {
            if (outcome.header.len > 0) self.core.gpa.free(outcome.header);
            if (outcome.reply.len > 0) self.core.gpa.free(outcome.reply);
        }
        operation.outcome = endOfWork(target).dupe(arena) catch return refuse(operation, "out of memory");
        operation.text = Core.workText(arena, outcome.header, outcome.reply) catch
            return refuse(operation, "out of memory");
        operation.is_error = outcome.status != .completed;
        if (outcome.status == .completed and outcome.reply.len > 0) {
            operation.reply_text = arena.dupe(u8, outcome.reply) catch return refuse(operation, "out of memory");
        }
        return;
    }
    const reply = self.replyOf(target) catch return refuse(operation, "out of memory");
    reply.retain();
    operation.reply = reply;
    self.registerWaitJob(target, operation.job);
}

/// Takes the queued prompts of `agent` for the caller of an operation.
fn takePrompts(self: *Loop, arena: Allocator, agent: *Node, done: []const u8, agent_id: []const u8) ![]const u8 {
    const gpa = self.core.gpa;
    const taken = agent.queued.items;
    const text = try promptsText(arena, taken, done, agent_id);
    if (taken.len == 0) return text;
    if (queueRefs(gpa, taken)) |refs| {
        self.sendTo(agent, .{ .prompts_returned = .{ .queue_refs = refs, .text = "" } });
    } else |_| self.lose(agent, .prompts_returned);
    const count: u32 = @intCast(taken.len);
    for (taken) |queued| queued.prompt.deinit(gpa);
    agent.queued.clearRetainingCapacity();
    self.advanceAgent(agent, .{ .unqueued = count });
    self.publish();
    return text;
}

fn promptsText(arena: Allocator, prompts: []const Queued, done: []const u8, agent_id: []const u8) ![]const u8 {
    if (prompts.len == 0) return arena.print("{s} agent {s}", .{ done, agent_id });
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s} agent {s}. These prompts were in its queue:", .{ done, agent_id });
    for (prompts) |queued| {
        try out.writer.writeAll("\n\n");
        try out.writer.writeAll(queued.prompt.text);
    }
    return out.written();
}

/// The last assistant text in the history of `session`, trimmed.
fn lastText(session: *const Session) []const u8 {
    const messages = session.history_state.inner.history.items(.message);
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        switch (messages[index]) {
            .assistant => |said| {
                const trimmed = std.mem.trim(u8, said.text, &std.ascii.whitespace);
                if (trimmed.len > 0) return trimmed;
            },
            else => {},
        }
    }
    return "";
}

/// Whether input for `agent` waits without starting a turn.
fn holdsInput(self: *Loop, agent: *const Node) bool {
    if (self.tree.stopping or self.isRestarting() or self.selectionOf(agent).isNone()) return true;
    return self.session_starts > 0 or self.moving == agent or (self.restart_pending and agent.lifetime == .session);
}

/// Starts a turn for each agent whose input waits, when it is free. Input
/// waits while the answer to a restart is on its way, so the restart finds
/// the core idle.
fn wakeHeld(self: *Loop) void {
    {
        self.tree.lockPointers();
        defer self.tree.unlockPointers();
        var all = self.tree.iterate();
        while (all.next()) |agent| self.wakeHeldAgent(agent);
    }
}

/// Releases `agent`'s held input once holds clear, and records non-waking
/// events.
fn wakeHeldAgent(self: *Loop, agent: *Node) void {
    const held = self.holdsInput(agent);
    if (held != agent.machine().held) self.advanceAgent(agent, .{ .hold = held });
    if (held or isBusy(agent) or wakingEvents(agent) > 0) return;
    self.flushQuietEvents(agent);
    self.showState(agent);
}

/// Adds the events that wait for `agent`, then `hook_prompts` and `queued`, to its history.
/// Takes ownership of both prompt lists.
fn takeInput(self: *Loop, agent: *Node, hook_prompts: Core.Prompts, queued: *const Taken) !void {
    const gpa = self.core.gpa;
    self.addEvents(agent) catch |err| {
        for (hook_prompts.items()) |prompt| prompt.deinit(gpa);
        queued.free(gpa);
        return err;
    };
    self.addHookPrompts(agent, hook_prompts) catch |err| {
        queued.free(gpa);
        return err;
    };
    try self.addQueued(agent, queued);
}

/// Records the prompts of `before_turn_end` hooks and sends each one. Takes
/// ownership of them.
fn addHookPrompts(self: *Loop, agent: *Node, prompts: Core.Prompts) !void {
    const time = self.clock();
    for (prompts.items(), 0..) |prompt, index| {
        self.addPrompt(agent, prompt, null, time) catch |err| {
            for (prompts.items()[index + 1 ..]) |rest| rest.deinit(self.core.gpa);
            return err;
        };
    }
}

/// Records the prompts that left the queue of `agent` and sends each one. Takes
/// ownership of them.
fn addQueued(self: *Loop, agent: *Node, taken: *const Taken) !void {
    for (taken.items(), 0..) |queued, index| {
        const ref = if (queued.announced) queued.ref else null;
        self.addPrompt(agent, queued.prompt, ref, taken.time) catch |err| {
            for (taken.items()[index + 1 ..]) |rest| rest.prompt.deinit(self.core.gpa);
            return err;
        };
    }
}

/// Records `prompt`, which it takes ownership of, and sends it. With
/// `announced_ref`, clients have the content from the queued message with that
/// `queue_ref`.
fn addPrompt(self: *Loop, agent: *Node, prompt: provider.Prompt, announced_ref: ?u32, time: i64) !void {
    const gpa = self.core.gpa;
    const session = agent.session.require();
    if (announced_ref) |ref| {
        const id = try session.addPrompt(prompt, time);
        return self.received(agent, .{ .user_message = .{ .id = id, .queue_ref = ref, .time = time } });
    }
    const copy = prompt.dupe(gpa) catch null;
    const id = session.addPrompt(prompt, time) catch |err| {
        if (copy) |unsent| unsent.deinit(gpa);
        return err;
    };
    const shown = copy orelse return self.lose(agent, .user_message);
    self.received(agent, .{ .user_message = .{
        .id = id,
        .text = shown.text,
        .occurrences = shown.occurrences,
        .payloads = shown.payloads,
        .time = time,
    } });
}

/// Adds the events that wait for `agent` to its session's history.
fn addEvents(self: *Loop, agent: *Node) !void {
    const gpa = self.core.gpa;
    const waiting = &agent.events;
    var consumed: usize = 0;
    defer {
        const rest = waiting.items[consumed..];
        @memmove(waiting.items[0..rest.len], rest);
        waiting.shrinkRetainingCapacity(rest.len);
    }
    waiting.lockPointers();
    defer waiting.unlockPointers();
    for (waiting.items) |pending| {
        const id = try agent.session.require().addPost(pending.post, pending.time, pending.recorded);
        if (pending.recorded == null) self.sendRecordedPost(agent, &pending, id);
        pending.deinit(gpa);
        consumed += 1;
    }
}

/// Takes the session of `spawn`, adds its agent to the tree, and delivers its
/// initial task in the same step so concurrent spawns cannot bypass
/// `jig.limits.agents`.
fn startChild(self: *Loop, spawn: *Core.Spawn) void {
    const core = self.core;
    if (self.tree.stopping) return answerSpawn(core, spawn, .stopping);
    const session = spawn.session;
    if (self.agentWith(session.id) != null) return answerSpawn(core, spawn, .already_running);
    const parent = self.agentWith(session.caller orelse "") orelse return answerSpawn(core, spawn, .no_parent);
    if (parent.machine().stopping) return answerSpawn(core, spawn, .stopping);
    const child = self.createChild(session) catch return answerSpawn(core, spawn, .out_of_memory);
    child.active_ms = std.Io.Clock.real.now(core.io).toMilliseconds();
    _ = ensureFreshPlace(child);
    self.tree.reserve(core.gpa) catch return self.refuseSpawn(spawn, child, .out_of_memory);
    const added = wire.own(protocol.AgentSnapshot, core.gpa, snapshotBelow(child, parent)) catch
        return self.refuseSpawn(spawn, child, .out_of_memory);
    const spawned = self.tree.spawn(child.number, parent.number, child, self.limits(), core.retry.max_retries);
    if (spawned != .started) {
        added.deinit(core.gpa);
        return self.refuseSpawn(spawn, child, switch (spawned) {
            .started => unreachable,
            .stopping => .stopping,
            .agent_limit => .agent_limit,
            .depth_limit => .depth_limit,
        });
    }
    session.out = child.directSink();
    assert(session.depth == self.tree.depth(child.number));
    child.held = spawn.held;
    if (child.lifetime == .work) self.ephemeral_agents += 1;
    if (child.lifetime != .session) self.saveNumber(child.number);
    if (self.restart_pending and child.lifetime == .session) setFact(child, .pause_for_restart);
    self.send(.{ .agent_started = added });
    if (self.clients.hasTranscript(child.id)) self.sendState(child);
    const sending: Core.Sending = .{
        .sender = parent.id,
        .to = &.{child.id},
        .payload = .{ .text = spawn.task, .origin = .agent },
        .arena = spawn.arena,
    };
    spawn.send_outcome = self.sendOne(parent, child.id, &sending);
    answerSpawn(core, spawn, .started);
}

/// Saves the number of an agent without a journal, so that no later agent of
/// the session gets it.
fn saveNumber(self: *Loop, number: u32) void {
    if (number <= self.saved_number) return;
    const core = self.core;
    const dir = core.session_dir orelse return;
    Journal.saveAgentNumber(core.io, dir, core.id, number) catch |err| {
        var buffer: [192]u8 = undefined;
        const text = std.mem.print(&buffer, "cannot save agent {s}/{d}: {t}", .{ core.id, number, err }) catch
            "cannot save an agent";
        return self.sendNotice(.err, text);
    };
    self.saved_number = number;
}

/// Removes each ephemeral agent whose work ended, with the agents below it.
fn removeEphemeral(self: *Loop) void {
    if (self.tree.stopping) return;
    while (self.ephemeral_agents > 0) {
        const top = self.removableAgent() orelse return;
        const number = top.number;
        while (self.tree.get(number) != null) {
            if (!self.removeAgent(self.lastAtOrBelow(top))) return;
        }
    }
}

fn removableAgent(self: *Loop) ?*Node {
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        if (agent.lifetime == .work and self.mayRemove(agent)) return agent;
    }
    return null;
}

/// Whether no agent at or below `top` works, is viewed, or is in use by a task.
fn mayRemove(self: *Loop, top: *const Node) bool {
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        if (agent != top and !self.tree.isBelow(agent.number, top.number)) continue;
        if (!agent.machine().quiescent() or !agent.session.isOwned()) return false;
        if (agent.held or agent.quiescent_hooks > 0 or self.moving == agent) return false;
        if (self.clients.views(agent.id)) return false;
        if (self.open_dialogs.holds(agent.id)) return false;
        if (self.core.jobs.hasBusy(agent.id)) return false;
        if (agent.session.require().deferIfReadingHistory()) return false;
    }
    return true;
}

/// The agent with the highest number among `top` and the agents below it. No
/// agent is below it, since a child has a higher number than its parent.
fn lastAtOrBelow(self: *Loop, top: *Node) *Node {
    var last = top;
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        if (self.tree.isBelow(agent.number, top.number)) last = agent;
    }
    return last;
}

fn removeAgent(self: *Loop, agent: *Node) bool {
    const core = self.core;
    assert(agent.lifetime != .session);
    if (!core.jobs.tryRemoveFor(agent.id)) return false;
    self.saveUsage(agent);
    if (!agent.session.require().tryDetach()) return false;
    core.currentRegistry().agentStop(agent.id);
    if (core.gpa.dupe(u8, agent.id)) |id| {
        self.send(.{ .agent_removed = id });
    } else |_| self.lose(self.rootAgent(), .agent_removed);
    if (agent.lifetime == .work) self.ephemeral_agents -= 1;
    const number = agent.number;
    self.tree.remove(number);
    self.freeChildWith(agent, true);
    return true;
}

fn hasPersistentBusyChildren(self: *Loop) bool {
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        if (agent.lifetime == .session and agent.isActive()) return true;
    }
    return false;
}

fn saveAllUsage(self: *Loop) void {
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| self.saveUsage(agent);
}

/// Records the usage of `agent`, when it has no journal on disk, in the journal
/// of the nearest agent above it that has one.
fn saveUsage(self: *Loop, agent: *Node) void {
    if (agent.lifetime == .session) return;
    var above = agent.parent() orelse return;
    while (above.lifetime != .session) above = above.parent() orelse return;
    const records = self.core.takeUnsavedUsage(agent.id, above.id) catch return;
    defer self.core.gpa.free(records);
    for (records) |used| self.recordUsage(above, used);
}

/// Records `used` in the journal of `target`. Takes ownership of `used`.
fn recordUsage(self: *Loop, target: *Node, used: Core.AuxiliaryUsage) void {
    const gpa = self.core.gpa;
    switch (target.session.state) {
        .owned => |session| {
            defer used.deinit(gpa);
            if (!self.load(target)) return;
            session.recordAuxiliaryUsage(used);
            if (target.parent() != null and target.machine().quiescent()) self.unload_pending = true;
            self.syncIdleCompress(target);
        },
        .borrowed => target.pending_records.append(gpa, .{
            .time = used.time,
            .kind = .{ .usage = used },
        }) catch used.deinit(gpa),
    }
}

/// Adds the child agents that the files of the session hold to the tree,
/// without their history. A parent comes before its children, since it has
/// the lower number.
fn restoreChildren(self: *Loop, resuming: ?*Core.Resuming) void {
    const core = self.core;
    const dir = core.session_dir orelse return;
    const numbers = Journal.agentNumbers(core.gpa, core.io, dir, core.id) catch {
        self.sendNotice(.err, "out of memory; child agents of the session could not be restored");
        return;
    };
    defer core.gpa.free(numbers);
    for (numbers) |number| {
        const restored = (core.restoreAgent(number) catch |err| {
            var buffer: [192]u8 = undefined;
            const text = std.mem.print(&buffer, "cannot read the session file of agent {s}/{d}: {t}", .{
                core.id,
                number,
                err,
            }) catch "cannot read the session file of an agent";
            self.sendNotice(.err, text);
            continue;
        }) orelse continue;
        defer deep.deinit(core.gpa, restored.jobs);
        const child = self.addRestored(restored.session) catch {
            restored.session.destroy();
            self.sendNotice(.err, "out of memory; a child agent of the session is missing");
            continue;
        };
        if (restored.resume_turn) setFact(child, .restored);
        if (resuming) |into| self.addResuming(into, child, restored.jobs);
    }
}

/// Restores the child agents and resumes the jobs that the restart records list.
fn restoreAll(self: *Loop) void {
    const core = self.core;
    const resuming = core.gpa.create(Core.Resuming) catch {
        self.sendNotice(.err, "out of memory; jobs could not resume");
        return self.restoreChildren(null);
    };
    resuming.* = .{ .arena = .init(core.gpa) };
    self.addResuming(resuming, self.rootAgent(), core.restart_jobs);
    self.restoreChildren(resuming);
    std.mem.reverse(Core.Resuming.Call, resuming.calls.items);
    self.startResuming(resuming);
}

/// Adds the jobs of `owner` that a restart record lists to `resuming`.
fn addResuming(self: *Loop, resuming: *Core.Resuming, owner: *Node, jobs: []const Journal.Restart.Job) void {
    const arena = resuming.arena.allocator();
    const session = owner.session.require();
    var added: usize = 0;
    for (jobs) |job| {
        tools.Jobs.validateCheckpoint(self.core.gpa, job.args_json, job.state, job.output) catch |err| {
            var buffer: [128]u8 = undefined;
            const warning = std.mem.print(&buffer, "job {d} cannot resume: {t}", .{ job.id, err }) catch
                "invalid job checkpoint";
            self.sendNotice(.err, warning);
            continue;
        };
        const copy = deep.dupe(arena, job) catch break;
        var ctx = session.resumeContext(arena, copy.call_id) catch break;
        resuming.calls.append(arena, .{
            .ctx = ctx,
            .tool = self.core.currentRegistry().find(copy.tool),
            .job = .{
                .id = copy.id,
                .tool = copy.tool,
                .label = copy.label,
                .call_id = copy.call_id,
                .parent_id = copy.parent_id,
                .script = copy.script,
                .args_json = copy.args_json orelse unreachable,
                .state = copy.state,
                .output = copy.output,
            },
        }) catch {
            ctx.release();
            break;
        };
        added += 1;
    } else {
        self.markResumingOwner(owner, added);
        return;
    }
    self.markResumingOwner(owner, added);
    self.sendNotice(.err, "out of memory; jobs could not resume");
}

fn markResumingOwner(self: *Loop, owner: *Node, added: usize) void {
    _ = self;
    if (added == 0) return;
    owner.resuming_jobs = true;
    if (!owner.machine().has_jobs) setFact(owner, .{ .jobs_running = true });
}

fn finishResumingJobs(self: *Loop) void {
    self.tree.lockPointers();
    var all = self.tree.iterate();
    while (all.next()) |agent| agent.resuming_jobs = false;
    self.tree.unlockPointers();
    self.showStates();
}

/// Starts the jobs in `resuming` on a worker, since a job that starts on the
/// loop can block it on its own queue.
fn startResuming(self: *Loop, resuming: *Core.Resuming) void {
    const core = self.core;
    const had_calls = resuming.calls.items.len > 0;
    for (resuming.calls.items) |call| core.jobs.reserveId(call.job.id);
    if (had_calls) {
        if (self.workers.start(core.io, Core.resumeJobsWorker, .{ core, resuming })) |_| {
            return;
        } else |_| self.sendNotice(.err, "jobs could not resume: no task is free");
    }
    resuming.deinit(core.gpa);
    if (had_calls) self.finishResumingJobs();
}

fn addRestored(self: *Loop, session: *Session) !*Node {
    const parent = self.agentWith(session.caller.?).?;
    const child = try self.createChild(session);
    errdefer self.destroyChild(child);
    try self.tree.reserve(self.core.gpa);
    self.tree.restore(child.number, parent.number, child, self.core.retry.max_retries);
    session.out = child.directSink();
    return child;
}

/// A node for `session` that is not in the tree yet.
fn createChild(self: *Loop, session: *Session) Allocator.Error!*Node {
    const gpa = self.core.gpa;
    const child = try gpa.create(Node);
    errdefer gpa.destroy(child);
    child.* = .init(self, session);
    child.title = try gpa.dupe(u8, session.title);
    errdefer gpa.free(child.title);
    child.cwd = try gpa.dupe(u8, session.place.cwd);
    return child;
}

/// Frees `child`, which `createChild` made and the tree does not hold.
fn destroyChild(self: *Loop, child: *Node) void {
    const gpa = self.core.gpa;
    gpa.free(child.title);
    gpa.free(child.cwd);
    gpa.destroy(child);
}

fn refuseSpawn(self: *Loop, spawn: *Core.Spawn, child: *Node, outcome: Core.Spawn.Outcome) void {
    self.destroyChild(child);
    answerSpawn(self.core, spawn, outcome);
}

/// The limits on the tree's agents.
fn limits(self: *Loop) agent_tree.Limits {
    const current = self.core.currentLimits();
    return .{ .agents = current.agents, .depth = current.depth };
}

fn answerSpawn(core: *Core, spawn: *Core.Spawn, outcome: Core.Spawn.Outcome) void {
    spawn.outcome = outcome;
    spawn.answered.set(core.io);
}

/// The agent with the id `id`. An empty id or `<session id>/0` resolves to the
/// root agent.
fn agentWith(self: *Loop, id: []const u8) ?*Node {
    if (id.len == 0) return self.rootAgent();
    const bare = protocol.bareId(id);
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (std.mem.eql(u8, agent.id, bare)) return agent;
    }
    return null;
}

fn freeChild(self: *Loop, agent: *Node) void {
    assert(agent.parent() != null);
    self.freeChildWith(agent, false);
}

fn freeChildWith(self: *Loop, agent: *Node, detached: bool) void {
    const gpa = self.core.gpa;
    assert(agent.activity_text == null);
    assert(agent.retry == null);
    assert(agent.reply == null);
    if (detached) {
        assert(agent.work.due_ns == null);
        assert(agent.quiescent_hooks == 0);
    }
    for (agent.events.items) |event| event.deinit(gpa);
    agent.events.deinit(gpa);
    agent.wait_jobs.deinit(gpa);
    for (agent.queued.items) |queued| queued.prompt.deinit(gpa);
    agent.queued.deinit(gpa);
    if (agent.stop_reason) |reason| gpa.free(reason);
    for (agent.hook_prompts.items()) |prompt| prompt.deinit(gpa);
    self.calls.dropAll(gpa, agent);
    if (agent.failure) |text| gpa.free(text);
    deep.deinit(gpa, agent.published);
    agent.streaming.deinit(gpa);
    agent.clearRecords(gpa);
    gpa.free(agent.title);
    gpa.free(agent.cwd);
    if (detached) {
        agent.session.require().destroyDetached();
    } else {
        agent.session.require().destroy();
    }
    gpa.destroy(agent);
}

/// Stops the jobs and tasks of a stopping agent and drops its input.
fn stopJobs(self: *Loop, agent: *Node) void {
    self.core.jobs.stopFor(agent.id);
    self.core.currentRegistry().agentStop(agent.id);
    self.dropInput(agent);
}

/// Applies an event to `agent` that must not emit commands.
fn setFact(agent: *Node, event: Agent.Event) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    agent.loop.tree.handle(agent.number, event, &out);
    assert(out.items.len == 0);
}

/// Whether `agent`'s turn repeats its current step's request after a
/// compaction made it shorter.
fn repeatsStep(agent: *const Node) bool {
    return switch (agent.machine().state) {
        .running => |run| run.overflowed,
        .idle, .starting, .before_end, .ending => false,
    };
}

fn beginWork(self: *Loop, agent: *Node) void {
    const most = agent.session.require().agentDefinition().limits;
    agent.work = .{
        .active = true,
        .spent_before = self.core.spentUsd(agent.id),
        .max_cost = most.cost,
    };
    const seconds = most.time orelse return;
    const wait_ns = std.math.lossyCast(i64, seconds * std.time.ns_per_s);
    agent.work.due_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds +| wait_ns;
    self.syncWorkTimer();
}

fn endWork(self: *Loop, agent: *Node) void {
    agent.work.active = false;
    agent.work.reached = null;
    if (agent.work.due_ns == null) return;
    agent.work.due_ns = null;
    self.syncWorkTimer();
}

/// Stops `agent` and the agents below it because its work reached `limit`.
fn stopAtLimit(self: *Loop, agent: *Node, limit: agents.WorkLimits.Kind) void {
    const had_due = agent.work.due_ns != null;
    agent.work.due_ns = null;
    if (agent.machine().stopping or agent.machine().quiescent()) {
        if (had_due) self.syncWorkTimer();
        return;
    }
    agent.work.limit = limit;
    if (agent.machine().busy()) {
        const gpa = self.core.gpa;
        if (agent.stop_reason) |old| gpa.free(old);
        agent.stop_reason = gpa.dupe(u8, limitText(limit)) catch null;
    }
    if (had_due) self.syncWorkTimer();
    self.stopAgent(agent);
}

fn limitText(limit: agents.WorkLimits.Kind) []const u8 {
    return switch (limit) {
        .steps => "the agent reached its step limit",
        .time => "the agent reached its time limit",
        .cost => "the agent reached its cost limit",
    };
}

/// What `agent` and the agents below it spent on its current work, in USD.
fn workCost(self: *Loop, agent: *const Node) f64 {
    return self.core.spentUsd(agent.id) - agent.work.spent_before;
}

/// Whether another step of `agent` would pass a limit on its work, or the cost
/// limit of an agent above it. Marks both, because the agent above can end its
/// work before `stopAtReachedLimits` runs.
fn atLimit(self: *Loop, agent: *Node) bool {
    if (agent.session.require().agentDefinition().limits.steps) |most| if (agent.work.step >= most) {
        agent.work.reached = .steps;
        self.limit_reached = true;
        return true;
    };
    var each: ?u32 = agent.number;
    while (each) |number| : (each = self.tree.parent(number)) {
        const above = self.tree.node(number);
        const most = above.work.max_cost orelse continue;
        if (!above.work.active or self.workCost(above) < most) continue;
        above.work.reached = .cost;
        agent.work.reached = .cost;
        self.limit_reached = true;
        return true;
    }
    return false;
}

fn stopAtReachedLimits(self: *Loop) void {
    if (!self.limit_reached) return;
    self.limit_reached = false;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const limit = agent.work.reached orelse continue;
        agent.work.reached = null;
        self.stopAtLimit(agent, limit);
    }
}

fn stopOverdue(self: *Loop) void {
    self.disarmWorkTimer();
    const now = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    var overdue: std.ArrayList(*Node) = .empty;
    defer overdue.deinit(self.core.gpa);
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const due = agent.work.due_ns orelse continue;
        if (due > now) continue;
        agent.work.due_ns = null;
        overdue.append(self.core.gpa, agent) catch {
            self.stopAtLimit(agent, .time);
        };
    }
    for (overdue.items) |agent| self.stopAtLimit(agent, .time);
    self.syncWorkTimer();
}

fn disarmWorkTimer(self: *Loop) void {
    self.work_timer.generation +%= 1;
    const cancel = self.work_timer.cancel orelse return;
    cancel.cancel(self.core.io);
    cancel.release(self.core.gpa);
    self.work_timer.cancel = null;
}

/// Sets the timer to the earliest time limit, or clears it when there is none.
fn syncWorkTimer(self: *Loop) void {
    self.disarmWorkTimer();
    if (self.ending) return;
    var earliest: ?i96 = null;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const due = agent.work.due_ns orelse continue;
        earliest = @min(earliest orelse due, due);
    }
    const due = earliest orelse return;
    const core = self.core;
    const wait_ns: u64 = @intCast(@max(0, due - std.Io.Clock.awake.now(core.io).nanoseconds));
    const failed = "Cannot start work timer: agent time limits do not apply";
    const cancel = Core.WarmCancel.create(core.gpa) catch return self.sendNotice(.err, failed);
    self.idle_group.concurrent(core.io, Core.workTimeWorker, .{
        core,
        self.work_timer.generation,
        wait_ns,
        cancel,
    }) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        return self.sendNotice(.err, failed);
    };
    self.work_timer.cancel = cancel;
}

fn disarmIdleLimit(self: *Loop) void {
    const cancel = self.idle_limit_timer.cancel orelse return;
    self.idle_limit_timer.generation +%= 1;
    cancel.cancel(self.core.io);
    cancel.release(self.core.gpa);
    self.idle_limit_timer.cancel = null;
}

/// Whether no UI is attached and no turn, job, queued prompt, or dialog is active.
fn mayEndIdle(self: *Loop) bool {
    return !self.ending and !self.tree.stopping and !self.restart_pending and
        self.clients.uis.items.len == 0 and
        self.open_dialogs.open.items.len == 0 and
        !self.busy();
}

/// Starts the idle limit's timer when the session becomes idle, and clears it
/// when the session is not idle.
fn syncIdleLimit(self: *Loop) void {
    if (!self.mayEndIdle()) return self.disarmIdleLimit();
    if (self.idle_limit_timer.cancel != null) return;
    const core = self.core;
    const limit = core.currentLimits().idle orelse return;
    const cancel = Core.WarmCancel.create(core.gpa) catch return;
    self.idle_group.concurrent(core.io, Core.idleLimitWorker, .{
        core,
        self.idle_limit_timer.generation,
        limit,
        cancel,
    }) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        return;
    };
    self.idle_limit_timer.cancel = cancel;
}

/// Ends the core, unless a function, a worker, or an attach is in progress.
/// The timer then starts again.
fn onIdleLimitPassed(self: *Loop, generation: u64) void {
    if (generation != self.idle_limit_timer.generation) return;
    self.disarmIdleLimit();
    if (!self.mayEndIdle() or !self.allQuiescent()) return;
    log.info("the session was idle for its limit and stops", .{});
    self.stop();
    self.core.end();
}

/// Resolves the reply of `agent`, which is quiescent.
fn finishWork(self: *Loop, agent: *Node) void {
    agent.wait_jobs.clearRetainingCapacity();
    const reply = agent.reply orelse return;
    agent.reply = null;
    const outcome = workOutcome(self.core.gpa, agent);
    const ended = endOfWork(agent);
    reply.resolve(outcome.status, outcome.header, outcome.reply, ended.dupe(self.core.gpa) catch .{ .end = ended.end });
    reply.release();
}

fn load(self: *Loop, agent: *Node) bool {
    const session = switch (agent.session.state) {
        .owned => |s| s,
        .borrowed => return true,
    };
    if (session.history_state.inner.loaded) return true;
    session.load() catch |err| {
        var buffer: [128]u8 = undefined;
        const text = std.mem.print(&buffer, "cannot read the history of agent {s}: {t}", .{ agent.id, err }) catch
            "cannot read the history of the agent";
        self.sendNoticeTo(agent, .err, text);
        return false;
    };
    return true;
}

fn unloadQuiescent(self: *Loop) void {
    if (!self.unload_pending) return;
    self.unload_pending = false;
    if (self.core.unload_quiescent == .never or self.tree.stopping) return;
    var all = self.tree.iterateChildren();
    while (all.next()) |agent| {
        const session = switch (agent.session.state) {
            .owned => |s| s,
            .borrowed => continue,
        };
        if (!session.canUnload() or !agent.machine().quiescent()) continue;
        session.unload();
    }
}

/// Returns the queued prompts of `agent` and drops its pending events.
fn dropInput(self: *Loop, agent: *Node) void {
    self.returnQueued(agent);
    for (agent.events.items) |event| event.deinit(self.core.gpa);
    agent.events.clearRetainingCapacity();
}

const WorkOutcome = struct {
    status: tools.Jobs.Status,
    header: []const u8,
    reply: []const u8,
};

/// How the last work of `agent` ended. Borrows from its session.
fn endOfWork(agent: *const Node) Core.WorkOutcome {
    const oom = agent.machine().out_of_memory;
    const session = agent.session.require();
    const is_root = session.number == 0;
    const end: agents.WorkEnd = if (oom)
        .failed
    else if (session.restart_interrupted.load(.acquire))
        .stopped
    else if (agent.work.limit) |limit|
        .{ .limit = limit }
    else if (session.abort.isSet())
        .stopped
    else if (session.problem.items.len > 0)
        .failed
    else
        .completed;
    const problem: []const u8 = if (oom)
        if (is_root) "the agent ran out of memory" else "the child agent ran out of memory"
    else if (session.restart_interrupted.load(.acquire))
        Session.restart_aborted
    else if (agent.work.limit) |limit|
        limitText(limit)
    else if (session.abort.isSet())
        if (is_root) "the agent was stopped" else "the child agent was stopped"
    else
        session.problem.items;
    return .{ .end = end, .text = lastText(session), .problem = problem };
}

/// The result of the work on `agent`: a header, then its last reply or why
/// its turn ended.
fn workOutcome(gpa: Allocator, agent: *const Node) WorkOutcome {
    const ended = endOfWork(agent);
    const reply = ended.text;
    const ending = ended.problem;
    const job_status: tools.Jobs.Status = switch (ended.end) {
        .completed => .completed,
        .failed => .failed,
        .stopped, .limit => .stopped,
    };
    const header = gpa.print("agent {s} finished", .{agent.id}) catch "";
    const body = if (reply.len > 0 and ending.len > 0)
        gpa.print("{s}\n\n[{s}]", .{ reply, ending }) catch ""
    else if (reply.len > 0)
        gpa.dupe(u8, reply) catch ""
    else if (ending.len > 0)
        gpa.print("[{s}]", .{ending}) catch ""
    else
        "";
    return .{ .status = job_status, .header = header, .reply = body };
}

/// Advances `agent` through `initial`. Jobs that started are applied before
/// each event, so a turn that started a job does not end quiescent. Jobs that
/// ended are applied after the events, so the event that carries a job's
/// result is counted first.
fn advanceAgent(self: *Loop, agent: *Node, initial: Agent.Event) void {
    const loads = switch (initial) {
        .prompted, .event_added => true,
        .resume_turn => |run| run,
        else => false,
    };
    var first = initial;
    if (loads and !agent.machine().busy() and !self.load(agent)) {
        self.dropInput(agent);
        first = .input_dropped;
    }
    const held = self.holdsInput(agent);
    if (first != .hold) {
        if (held and !agent.machine().held) {
            setFact(agent, .{ .hold = true });
        } else if (!held and agent.machine().held and canUnholdBefore(first)) {
            self.runAgentSteps(agent, .{ .hold = false });
        }
    }
    self.runAgentSteps(agent, first);
    if (agent.machine().has_jobs and !self.hasRunningJobs(agent)) {
        var buffer: [Agent.max_commands]Agent.Command = undefined;
        var out: Agent.Commands = .initBuffer(&buffer);
        self.tree.handle(agent.number, .{ .jobs_running = false }, &out);
        assert(self.executeAgent(agent, out.items) == null);
    }
    self.syncIdleCompress(agent);
    self.showState(agent);
}

fn canUnholdBefore(event: Agent.Event) bool {
    return switch (event) {
        .input_dropped, .unqueued, .interrupt, .stop_requested => false,
        else => true,
    };
}

fn runAgentSteps(self: *Loop, agent: *Node, initial: Agent.Event) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var out: Agent.Commands = .initBuffer(&buffer);
    var next: ?Agent.Event = initial;
    while (next) |event| {
        const was_active = agent.isActive();
        const was_busy = agent.machine().busy();
        if (!agent.machine().has_jobs and self.hasRunningJobs(agent)) setFact(agent, .{ .jobs_running = true });
        out.clearRetainingCapacity();
        self.tree.handle(agent.number, event, &out);
        if (!was_busy and agent.machine().busy()) {
            if (agent.parent() == null) self.disarmCacheWarm();
            if (!agent.work.active) self.beginWork(agent);
            self.startActivity(agent);
        }
        next = self.executeAgent(agent, out.items);
        if (was_active and !agent.isActive()) {
            self.stopActivity(agent);
            self.flushQuietEvents(agent);
            if (agent.parent() == null and event != .compaction_ended) self.armCacheWarm(agent);
        }
    }
}

fn startActivity(self: *Loop, agent: *Node) void {
    switch (agent.session.state) {
        .owned => |session| session.problem.clearRetainingCapacity(),
        .borrowed => {},
    }
    if (agent.activity_text) |old| self.core.gpa.free(old);
    agent.activity_text = null;
    if (agent.failure) |old| self.core.gpa.free(old);
    agent.failure = null;
    if (agent.retry) |old| old.deinit(self.core.gpa);
    agent.retry = null;
    if (agent.turn_started_ms == null) {
        const now_ms = std.Io.Clock.real.now(self.core.io).toMilliseconds();
        agent.turn_started_ms = now_ms;
        agent.active_ms = now_ms;
        agent.calls = 0;
    }
    self.publish();
    _ = self.syncActivity(agent);
    self.sendAgent(agent);
    self.showState(agent);
    self.markWaitProgress(agent);
}

fn stopActivity(self: *Loop, agent: *Node) void {
    self.calls.endTurn(self.core.gpa, agent);
    switch (agent.session.state) {
        .owned => |session| if (session.turn_context != null) session.release(),
        .borrowed => {},
    }
    if (agent.activity_text) |old| self.core.gpa.free(old);
    agent.activity_text = null;
    if (agent.retry) |old| old.deinit(self.core.gpa);
    agent.retry = null;
    agent.turn_started_ms = null;
    agent.active_ms = std.Io.Clock.real.now(self.core.io).toMilliseconds();
    agent.return_to = null;
    const reason: protocol.AgentState.Ended.Reason = if (agent.machine().paused_for_restart)
        .paused
    else if (agent.machine().out_of_memory)
        .failed
    else if (agent.machine().waiting_for_user or agent.machine().stopping)
        .interrupted
    else if (agent.failure != null)
        .failed
    else
        .completed;
    agent.ended = .{ .reason = reason, .time = self.clock() };
    agent.reported = null;
    self.publish();
    _ = self.syncActivity(agent);
    self.sendAgent(agent);
    self.showState(agent);
    self.markWaitProgress(agent);
}

fn executeAgent(self: *Loop, agent: *Node, commands: []const Agent.Command) ?Agent.Event {
    const core = self.core;
    for (commands, 0..) |command, index| switch (command) {
        .run_hooks => |hooks| return self.runHooks(agent, hooks),
        .take_input => {
            const hook_prompts = agent.hook_prompts;
            agent.hook_prompts.len = 0;
            const session = agent.session.require();
            agent.abort.reset();
            if (session.turn_context == null) {
                session.turn_context = .{ .waited = null, .prompt_arena = .init(core.gpa) };
            }
            if (agent.machine().out_of_memory) {
                for (hook_prompts.items()) |prompt| prompt.deinit(core.gpa);
                return .out_of_memory;
            }
            const queued = self.takeQueued(agent);
            self.takeInput(agent, hook_prompts, &queued) catch return .out_of_memory;
        },
        .return_prompts => {
            self.returnQueued(agent);
            self.publish();
        },
        .notice => |problem| self.executeNotice(agent, problem),
        .stop_jobs => self.stopJobs(agent),
        .quiesced => {
            _ = ensureFreshPlace(agent);
            self.endWork(agent);
            self.finishWork(agent);
            self.saveUsage(agent);
            if (agent.parent() != null) self.unload_pending = true;
            self.runQuiescentHooks(agent);
        },
        .turn => |turn_cmd| {
            if (self.executeRun(agent, turn_cmd, commands[index + 1 ..])) |event| return event;
        },
    };
    return null;
}

/// Holds back all turns if there are `session_start` hooks. The caller must then
/// call `runSessionStartHooks`.
fn holdForSessionStart(self: *Loop) bool {
    if (!self.core.currentRegistry().hasSessionStart()) return false;
    self.session_starts += 1;
    return true;
}

fn runSessionStartHooks(self: *Loop, reason: SessionStart) void {
    const core = self.core;
    const args = .{ core, core.currentRegistry(), reason, &self.session_start_abort };
    self.workers.start(core.io, workSessionStart, args) catch {
        self.sendNotice(.err, "Cannot run the session_start hooks");
        self.endSessionStart();
    };
}

fn endSessionStart(self: *Loop) void {
    self.session_starts -= 1;
    if (self.session_starts == 0) self.wakeHeld();
}

/// Runs the `agent_quiescent` hooks on a worker. `agent` does not wait for
/// them. Skipped when the core is shutting down or force-restarting.
fn runQuiescentHooks(self: *Loop, agent: *Node) void {
    if (self.ending or self.tree.stopping or self.restart_forced) return;
    const core = self.core;
    if (!core.currentRegistry().hasAgentQuiescent()) return;
    agent.quiescent_hooks += 1;
    self.quiescent_workers.start(core.io, workQuiescent, .{
        core,
        agent,
        endOfWork(agent).end,
        agent.session.require().notifier(),
        &self.quiescent_abort,
    }) catch {
        agent.quiescent_hooks -= 1;
        self.sendNoticeTo(agent, .err, "Cannot run the agent_quiescent hooks");
    };
}

fn runHooks(self: *Loop, agent: *Node, hooks: Agent.Hooks) ?Agent.Event {
    const core = self.core;
    switch (hooks) {
        .start => {
            const session = agent.session.require();
            const is_new = !agent.started and !session.hasReply();
            agent.started = true;
            const registry = core.currentRegistry();
            const spawned = is_new and registry.hasAgentSpawn();
            if (!spawned and !registry.hasTurnStart()) return .{ .hooks_ran = .start };
            _ = ensureFreshPlace(agent);
            const args = .{ core, agent, session.notifier(), session.metadata(), spawned };
            self.workers.start(core.io, workStart, args) catch return .{ .hooks_ran = .start };
            return null;
        },
        .before_end => {
            if (agent.machine().out_of_memory or !core.currentRegistry().hasBeforeTurnEnd()) {
                return .{ .hooks_ran = .{ .before_end = 0 } };
            }
            _ = ensureFreshPlace(agent);
            const session = agent.session.require();
            const run = session.metadata();
            self.workers.start(core.io, workBeforeEnd, .{ core, agent, session.notifier(), run }) catch {
                return .{ .hooks_ran = .{ .before_end = 0 } };
            };
            return null;
        },
        .end => {
            if (!core.currentRegistry().hasTurnEnd()) return .{ .hooks_ran = .end };
            _ = ensureFreshPlace(agent);
            const session = agent.session.require();
            const args = .{ core, agent, session.notifier(), session.metadata() };
            self.workers.start(core.io, workEnd, args) catch return .{ .hooks_ran = .end };
            return null;
        },
    }
}

fn executeNotice(self: *Loop, agent: *Node, problem: Agent.Problem) void {
    switch (problem) {
        .continue_limit => {
            const msg = std.fmt.comptimePrint(
                "before_turn_end hooks continued a turn {d} times in a row, so it ends",
                .{max_continues},
            );
            self.sendNoticeTo(agent, .info, msg);
        },
        .interrupted => {
            const reason = agent.stop_reason;
            agent.stop_reason = null;
            defer if (reason) |text| self.core.gpa.free(text);
            agent.session.require().notify(.warning, reason orelse "Interrupted");
        },
        .out_of_memory => {
            if (agent.parent() == null) self.sendNotice(.err, "out of memory");
        },
    }
}

fn executeRun(
    self: *Loop,
    agent: *Node,
    command: Turn.Command,
    remaining: []const Agent.Command,
) ?Agent.Event {
    switch (command) {
        .compact, .wait_tools, .prepare, .stream, .wait_retry => {
            if (command == .prepare) {
                _ = ensureFreshPlace(agent);
                if (!repeatsStep(agent)) agent.work.step += 1;
                agent.session.require().step = agent.work.step;
                agent.session.require().work_cost = self.workCost(agent);
                self.markWaitProgress(agent);
            }
            if (self.runCommand(agent, command)) |event| return .{ .turn = event };
            return null;
        },
        .end_step => {
            if (!self.core.currentRegistry().hasStepEnd()) return .{ .turn = .step_ended };
            if (self.runCommand(agent, command)) |event| return .{ .turn = event };
            return null;
        },
        .check => |index| {
            if (self.startCalls(agent, index)) |event| return .{ .turn = event };
            return null;
        },
        .call => {
            if (self.continueCalls(agent, .run)) |event| return .{ .turn = event };
            return null;
        },
        .change => {
            if (self.continueCalls(agent, .change)) |event| return .{ .turn = event };
            return null;
        },
        .reset_abort => {
            agent.abort.reset();
            if (agent.pending_interrupt == .steer) agent.pending_interrupt = null;
        },
        .add_prompts => {
            // After an interrupt, queued prompts return to the user instead of steering.
            if (!agent.abort.isSet()) {
                const taken = self.takeQueued(agent);
                self.addQueued(agent, &taken) catch
                    return self.runOutOfMemory(agent, remaining);
            }
        },
        .add_events => self.addEvents(agent) catch return self.runOutOfMemory(agent, remaining),
        .check_model => {
            const session = agent.session.require();
            if (!repeatsStep(agent) and self.atLimit(agent)) return null;
            const event = session.execute(command) catch return self.runOutOfMemory(agent, remaining);
            if (event) |answered| return .{ .turn = answered };
        },
        .drop_shown => {
            self.clients.dropping = true;
            defer self.clients.dropping = false;
            _ = agent.session.require().execute(command) catch return self.runOutOfMemory(agent, remaining);
            if (!keepsText(remaining)) self.finishReply(agent, null);
        },
        .keep_reply, .keep_text => {
            _ = agent.session.require().execute(command) catch return self.runOutOfMemory(agent, remaining);
            self.sendReply(agent, command == .keep_reply);
        },
        .record_interrupted => {
            agent.session.require().recordInterrupted(agent.stop_reason) catch
                return self.runOutOfMemory(agent, remaining);
        },
        .notice => |problem| {
            if (problem == .interrupted) if (agent.stop_reason) |reason| {
                defer {
                    self.core.gpa.free(reason);
                    agent.stop_reason = null;
                }
                agent.session.require().notify(.warning, reason);
                return null;
            };
            const event = agent.session.require().execute(command) catch return self.runOutOfMemory(agent, remaining);
            if (event) |answered| return .{ .turn = answered };
        },
        .end => {
            if (agent.stop_reason) |reason| {
                self.core.gpa.free(reason);
                agent.stop_reason = null;
            }
            agent.session.require().release();
            self.clearReply(agent);
        },
        else => {
            const event = agent.session.require().execute(command) catch return self.runOutOfMemory(agent, remaining);
            if (event) |answered| return .{ .turn = answered };
        },
    }
    return null;
}

/// Sends the reply that the session recorded to the subscriptions to `agent`
/// without `stream`. Without `whole`, the session kept only its text, and
/// only when the text is not blank.
fn sendReply(self: *Loop, agent: *Node, whole: bool) void {
    const id = agent.session.require().keptReply();
    self.finishReply(agent, id);
    if (!self.clients.hasFinished(agent.id)) return;
    const gpa = self.core.gpa;
    const streaming = &agent.streaming;
    if (streaming.lost) return self.clients.loseFinished(agent.id, .reply);
    const time = streaming.time orelse return;
    const text = streaming.text.items;
    if (!whole and std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return;
    const reply = wire.own(@FieldType(protocol.Message, "reply"), gpa, .{
        .id = id,
        .time = time,
        .thinking = if (whole) streaming.thinking.items else "",
        .text = text,
    }) catch return self.clients.loseFinished(agent.id, .reply);
    self.clients.sendFinished(gpa, agent.id, .{ .reply = reply });
    if (!whole) return;
    streaming.calls.lockPointers();
    defer streaming.calls.unlockPointers();
    for (streaming.calls.items) |entry| {
        if (entry.message.tool_call.streaming) continue;
        var call = entry.message.tool_call;
        call.id = id;
        const copy = wire.own(@FieldType(protocol.Message, "tool_call"), gpa, call) catch {
            self.clients.loseFinished(agent.id, .tool_call);
            continue;
        };
        self.clients.sendFinished(gpa, agent.id, .{ .tool_call = copy });
    }
}

fn keepsText(remaining: []const Agent.Command) bool {
    for (remaining) |later| if (later == .turn and later.turn == .keep_text) return true;
    return false;
}

/// Ends the reply that streams, if any. `id` is null when it was not recorded.
fn finishReply(self: *Loop, agent: *Node, id: ?u32) void {
    if (!agent.streaming.open) return;
    agent.streaming.open = false;
    self.sendTo(agent, .{ .reply_finished = .{ .id = id } });
}

fn clearReply(self: *Loop, agent: *Node) void {
    self.finishReply(agent, null);
    agent.streaming.clear(self.core.gpa);
}

/// Handles `OutOfMemory` from a `Turn.Command`. When the current turn already
/// emitted `.end` later in `remaining`, marks `out_of_memory` so `.end` still
/// releases the session and hooks wind down without panicking on state.
fn runOutOfMemory(self: *Loop, agent: *Node, remaining: []const Agent.Command) ?Agent.Event {
    for (remaining) |later| {
        if (later == .turn and later.turn == .end) {
            setFact(agent, .turn_ended_out_of_memory);
            if (agent.parent() == null) self.sendNotice(.err, "out of memory");
            return null;
        }
    }
    return .{ .turn = .out_of_memory };
}

fn runCommand(self: *Loop, agent: *Node, command: Turn.Command) ?Turn.Event {
    const io = self.core.io;
    const ref = handOff(agent);
    self.workers.start(io, worker, .{ agent, ref, command }) catch {
        restore(.{ .agent = agent, .session = ref });
        ref.value.notify(.err, "No task is free to run the request");
        return .out_of_memory;
    };
    return null;
}

/// Borrows `agent`'s session for a worker. The loop cannot reach it until
/// `restore` releases the `Ref`.
fn handOff(agent: *Node) Borrowed(*Session).Ref {
    const ref = agent.session.borrow();
    ref.value.out = agent.workerSink();
    return ref;
}

fn restore(returned: Returned) void {
    returned.session.value.out = returned.agent.directSink();
    returned.agent.session.release(returned.session);
    returned.session.value.flushTitle();
    returned.session.value.flushVars();
    returned.agent.flushRecords();
    _ = ensureFreshPlace(returned.agent);
}

fn worker(agent: *Node, ref: Borrowed(*Session).Ref, command: Turn.Command) void {
    const session = ref.value;
    const core = session.core;
    const event: Turn.Event = if (session.execute(command)) |answered|
        answered.?
    else |err| switch (err) {
        error.OutOfMemory => .out_of_memory,
    };
    const answered: Answer = .{ .returned = .{ .agent = agent, .session = ref }, .event = event };
    core.events.putUncancelable(core.io, .{ .run = answered }) catch unreachable;
}

fn workBatch(agent: *Node, ref: Borrowed(*Session).Ref) void {
    const session = ref.value;
    const core = session.core;
    session.runStep(&session.batch.?);
    const returned: Returned = .{ .agent = agent, .session = ref };
    core.events.putUncancelable(core.io, .{ .batch = returned }) catch unreachable;
}

fn workStart(core: *Core, agent: *Node, notify: tools.Notify, run: tools.Context.Metadata, spawned: bool) void {
    const registry = core.currentRegistry();
    if (spawned) registry.agentSpawn(run, agent.abort, notify);
    if (!agent.abort.isSet()) {
        const hooks = trace.begin("agent.turn_start");
        defer hooks.end();
        registry.turnStart(run, agent.abort, notify);
    }
    core.events.putUncancelable(core.io, .{ .started = agent }) catch unreachable;
}

/// `registry` stays valid until the worker ends, also after a reload.
fn workSessionStart(core: *Core, registry: *const Registry, reason: SessionStart, abort: *const Latch) void {
    defer core.events.putUncancelable(core.io, .session_start_ran) catch unreachable;
    const notify = core.root.notifier();
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const entered = core.enterSessionSnapshot(arena_state.allocator(), core.id) catch
        return notify.send(notify.ctx, .err, "out of memory; the session_start hooks did not run");
    const seen = entered orelse return;
    defer core.leave(seen.place);
    registry.sessionStart(seen.metadata, reason, abort, notify);
}

fn workQuiescent(
    core: *Core,
    agent: *Node,
    end: agents.WorkEnd,
    notify: tools.Notify,
    abort: *const Latch,
) void {
    defer core.events.putUncancelable(core.io, .{ .quiescent_hooks_ran = agent }) catch unreachable;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const entered = core.enterSessionSnapshot(arena_state.allocator(), agent.id) catch
        return notify.send(notify.ctx, .err, "out of memory; the agent_quiescent hooks did not run");
    const seen = entered orelse return;
    defer core.leave(seen.place);
    core.currentRegistry().agentQuiescent(seen.metadata, end, abort, notify);
}

fn workBeforeEnd(core: *Core, agent: *Node, notify: tools.Notify, run: tools.Context.Metadata) void {
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    var returned: std.ArrayList([]const u8) = .empty;
    const arena = arena_state.allocator();
    core.currentRegistry().beforeTurnEnd(
        arena,
        run,
        agent.abort,
        notify,
        &returned,
    ) catch returned.clearRetainingCapacity();
    var prompts: Core.Prompts = .{};
    for (returned.items) |prompt| {
        if (prompts.len == prompts.buffer.len) break;
        prompts.buffer[prompts.len] = .{ .text = core.gpa.dupe(u8, prompt) catch break };
        prompts.len += 1;
    }
    core.events.putUncancelable(core.io, .{ .ending = .{ .agent = agent, .prompts = prompts } }) catch unreachable;
}

fn workEnd(core: *Core, agent: *Node, notify: tools.Notify, run: tools.Context.Metadata) void {
    {
        const hooks = trace.begin("agent.turn_end");
        defer hooks.end();
        core.currentRegistry().turnEnd(run, notify);
    }
    core.events.putUncancelable(core.io, .{ .done = agent }) catch unreachable;
}

fn abortAll(self: *Loop) void {
    const core = self.core;
    const status_guard = core.status.lock(core.io);
    defer status_guard.unlock(core.io);
    for (status_guard.value.sessions.items) |session| session.abort.set(core.io);
}

fn startCalls(self: *Loop, agent: *Node, index: u32) ?Turn.Event {
    const session = agent.session.require();
    assert(session.batch == null);
    assert(index < session.turn_context.?.stream.?.kept_calls.len);
    session.batch = Session.Batch.init(session, index) catch return .out_of_memory;
    return self.startStep(agent);
}

fn continueCalls(self: *Loop, agent: *Node, step: Session.Batch.Step) ?Turn.Event {
    const session = agent.session.require();
    const batch = &session.batch.?;
    batch.step = step;
    if (step == .run and batch.busy()) {
        assert(!session.abort.isSet());
        // ziglint-ignore: Z026
        session.call_controls.prepare(session, batch) catch {};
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
fn startStep(self: *Loop, agent: *Node) ?Turn.Event {
    const core = self.core;
    const session = agent.session.require();
    const batch = &session.batch.?;
    if (!batch.busy()) {
        if (batch.step == .change) batch.answer(session.abortMessage());
        return stepEnded(agent);
    }
    const ref = handOff(agent);
    self.workers.start(core.io, workBatch, .{ agent, ref }) catch {
        restore(.{ .agent = agent, .session = ref });
        batch.answer(switch (batch.step) {
            .check, .run => "not run: no task is free to run the call",
            .change => "the result is withheld: no task is free to run the hooks",
        });
        return stepEnded(agent);
    };
    return null;
}

fn stepEnded(agent: *Node) Turn.Event {
    const session = agent.session.require();
    var batch = session.batch.?;
    switch (batch.step) {
        .check => return .checked,
        .run => {
            session.call_controls.clear(session.core.gpa, session.core.io, &session.abort);
            return .ran;
        },
        .change => {},
    }
    session.batch = null;
    defer batch.deinit();
    session.recordBatch(&batch) catch return .out_of_memory;
    return .{ .called = @intCast(batch.calls.len) };
}

fn workerAnswered(self: *Loop, agent: *Node, event: Turn.Event) void {
    defer if (event == .streamed) self.clearReply(agent);
    if (agent.machine().compacting) return self.compacted(agent, event);
    if (self.tree.stopping and !agent.machine().stopping) {
        if (event == .out_of_memory) {
            setFact(agent, .stop_requested);
        } else {
            self.stopAgent(agent);
            if (agent.machine().state != .running) return;
        }
    } else if (agent.pending_interrupt) |kind| {
        agent.pending_interrupt = null;
        if (event != .out_of_memory) {
            self.advanceAgent(agent, .{ .interrupt = kind });
            if (agent.machine().state != .running) return;
        }
    } else if (agent.session.require().abort.isSet() and
        !agent.machine().interrupted and
        !(if (agent.currentTurnConst()) |run| run.interrupted != null else false) and
        event != .out_of_memory)
    {
        self.advanceAgent(agent, .{ .interrupt = .stop });
        if (agent.machine().state != .running) return;
    }
    var next = event;
    if (next == .streamed and next.streamed == .finished) {
        next.streamed.finished.events_pending = agent.events.items.len > 0;
    }
    self.advanceAgent(agent, .{ .turn = next });
}

/// Ends a manual compaction.
fn compacted(self: *Loop, agent: *Node, event: Turn.Event) void {
    var oom = event == .out_of_memory;
    if (!oom) {
        _ = agent.session.require().execute(.record_summary) catch {
            oom = true;
        };
    }
    const aborted = agent.session.require().abort.isSet();
    const kind = agent.pending_interrupt;
    agent.pending_interrupt = null;
    const steered = aborted and kind == .steer and !self.tree.stopping;
    const reason = agent.stop_reason;
    agent.stop_reason = null;
    defer if (reason) |text| self.core.gpa.free(text);
    if (oom) {
        self.sendNoticeTo(agent, .err, "Out of memory");
    } else if (aborted and !steered) {
        self.sendNoticeTo(agent, .warning, reason orelse "Interrupted");
    }
    agent.session.require().release();
    self.clearReply(agent);
    if (steered) agent.abort.reset();
    const end: Agent.CompactionEnd = if (oom) .out_of_memory else if (aborted and !steered) .interrupted else .done;
    self.advanceAgent(agent, .{ .compaction_ended = end });
    self.wakeHeldAgent(agent);
}

fn checkModelAgain(self: *Loop) void {
    self.stopAtReachedLimits();
    {
        self.tree.lockPointers();
        defer self.tree.unlockPointers();
        var all = self.tree.iterate();
        while (all.next()) |agent| {
            const run = agent.currentTurnConst() orelse continue;
            if (run.state != .waiting_model) continue;
            self.advanceAgent(agent, .{ .turn = .{ .model = agent.session.require().checkModel() } });
        }
    }
}

/// The current time in Unix milliseconds.
fn clock(self: *const Loop) i64 {
    return std.Io.Clock.real.now(self.core.io).toMilliseconds();
}

fn startCompact(self: *Loop, agent: *Node, args_json: []const u8) bool {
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
    return self.startCompactWith(agent, args.instructions);
}

fn startCompactWith(self: *Loop, agent: *Node, instructions_in: []const u8) bool {
    assert(!agent.isActive());
    if (agent.parent() == null) self.disarmCacheWarm();
    if (!self.load(agent)) return false;
    const session = agent.session.require();
    assert(session.turn_context == null);
    const core = self.core;
    const now = core.readyModel(session) orelse return false;
    const instructions = core.gpa.dupe(u8, instructions_in) catch return false;
    agent.abort.reset();
    session.turn_context = .{
        .waited = null,
        .now = now,
        .prompt_arena = .init(core.gpa),
        .instructions = instructions,
    };
    setFact(agent, .compaction_started);
    self.syncIdleCompress(agent);
    self.startActivity(agent);
    self.showState(agent);
    if (self.runCommand(agent, .{ .compact = .manual })) |event| self.compacted(agent, event);
    return true;
}

fn submit(self: *Loop, reply: Reply, agent: *Node, prompt: provider.Prompt, interrupt_now: bool) void {
    if (self.tree.refusal(null, agent.number, .{ .wakes = true }, self.limits())) |refused| {
        prompt.deinit(self.core.gpa);
        return switch (refused) {
            .stopping => self.fail(reply, .refused),
            .agent_limit => self.failMessage(reply, .refused, "maximum active agents reached"),
            .itself, .not_below => unreachable,
        };
    }
    if (self.selectionOf(agent).isNone()) {
        prompt.deinit(self.core.gpa);
        return self.fail(reply, .no_model);
    }
    if (!self.enqueue(agent, prompt)) {
        prompt.deinit(self.core.gpa);
        return self.fail(reply, .refused);
    }
    self.answer(reply, .prompt_send);
    self.prompted(agent);
    self.announceQueue(agent);
    if (interrupt_now and agent.queued.items.len > 0) _ = self.steer(agent);
}

/// Starts a turn for a prompt that joined the queue of `agent` when the agent
/// is free.
fn prompted(self: *Loop, agent: *Node) void {
    self.advanceAgent(agent, .{ .prompted = 1 });
}

fn enqueue(self: *Loop, agent: *Node, prompt: provider.Prompt) bool {
    const gpa = self.core.gpa;
    if (agent.queued.items.len >= Core.max_queued) return false;
    const queued: Queued = .{ .ref = self.nextQueueRef(), .prompt = prompt };
    const appended = if (agent.parent() == null)
        agent.queued.appendBounded(queued)
    else
        agent.queued.append(gpa, queued);
    appended catch return false;
    if (agent.isActive() or agent.machine().pausing) self.publish();
    return true;
}

/// Takes up to `Core.max_queued` prompts off the queue of `agent`.
fn takeQueued(self: *Loop, agent: *Node) Taken {
    if (agent.queued.items.len == 0) return .{};
    var taken: Taken = .{ .time = self.clock() };
    const count = @min(agent.queued.items.len, taken.buffer.len);
    taken.len = count;
    @memcpy(taken.buffer[0..count], agent.queued.items[0..count]);
    if (count == agent.queued.items.len) {
        agent.queued.clearRetainingCapacity();
    } else {
        @memmove(agent.queued.items[0 .. agent.queued.items.len - count], agent.queued.items[count..]);
        agent.queued.shrinkRetainingCapacity(agent.queued.items.len - count);
    }
    self.publish();
    return taken;
}

/// Ends the turn and stops running action functions. The loop keeps running
/// until its workers are done, because they can still send to it.
fn stop(self: *Loop) void {
    const core = self.core;
    self.tree.shutdown();
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        for (agent.queued.items) |queued| queued.prompt.deinit(core.gpa);
        agent.queued.clearRetainingCapacity();
        for (agent.events.items) |event| event.deinit(core.gpa);
        agent.events.clearRetainingCapacity();
    }
    self.cancelDialogs();
    self.failUiActions(true);
    self.disarmCacheWarm();
    self.disarmWorkTimer();
    self.change_dir_abort.set(core.io);
    self.session_start_abort.set(core.io);
    self.prepare_abort.set(core.io);
    self.complete_abort.set(core.io);
    self.search_abort.set(core.io);
    self.replay_abort.set(core.io);
    self.surface_view_abort.set(core.io);
    if (!self.quiescent_workers.idle()) self.armQuiescentGrace();
    self.abortAll();
    if (core.caller) |caller| caller.stop(caller.ctx);
    self.interruptStopped(self.tree.stop(null));
}

fn convertSubmittedImages(
    gpa: Allocator,
    items: []const attachments.PromptAttachment,
) Allocator.Error!struct {
    occurrences: []const attachments.AttachmentOccurrence,
    payloads: []const attachments.AttachmentPayload,
} {
    if (items.len == 0) return .{ .occurrences = &.{}, .payloads = &.{} };
    const occurrences = try gpa.alloc(attachments.AttachmentOccurrence, items.len);
    errdefer gpa.free(occurrences);
    const payloads = try gpa.alloc(attachments.AttachmentPayload, items.len);
    var built: usize = 0;
    errdefer {
        for (payloads[0..built]) |payload| payload.deinit(gpa);
        gpa.free(payloads);
    }
    for (items) |item| {
        const payload: attachments.AttachmentPayload = switch (item.kind) {
            .image => |image| .{ .image = try deep.dupe(gpa, image) },
            .paste => |paste| .{ .paste = try gpa.dupe(u8, paste) },
            .reference => continue,
        };
        payloads[built] = payload;
        occurrences[built] = .{ .range = item.range, .payload = @intCast(built) };
        built += 1;
    }
    return .{ .occurrences = occurrences[0..built], .payloads = payloads[0..built] };
}

/// Sends queued prompts back to the editor.
fn returnQueued(self: *Loop, agent: *Node) void {
    const gpa = self.core.gpa;
    const to_serial = agent.return_to;
    agent.return_to = null;
    const taken = agent.queued.items;
    if (taken.len == 0) {
        return;
    }
    assert(taken.len <= Core.max_queued);
    var parts: [Core.max_queued][]const u8 = undefined;
    var returned: usize = 0;
    var next_offset: usize = 0;
    {
        agent.queued.lockPointers();
        defer agent.queued.unlockPointers();
        var returned_items: std.ArrayList(attachments.PromptAttachment) = .empty;
        var item_oom = false;
        for (taken) |queued| {
            const prompt = queued.prompt;
            const has_text = std.mem.trim(u8, prompt.text, &std.ascii.whitespace).len > 0;
            if (!has_text and prompt.occurrences.len == 0) continue;
            const base_offset: u32 = @intCast(@min(next_offset, std.math.maxInt(u32)));
            if (has_text) {
                if (returned > 0) next_offset += 2;
                const placed_offset: u32 = @intCast(@min(next_offset, std.math.maxInt(u32)));
                parts[returned] = prompt.text;
                returned += 1;
                next_offset += prompt.text.len;
                if (!item_oom) appendRebasedReturned(gpa, &returned_items, prompt, placed_offset) catch {
                    item_oom = true;
                };
            } else if (!item_oom) {
                appendRebasedReturned(gpa, &returned_items, prompt, base_offset) catch {
                    item_oom = true;
                };
            }
        }
        const text = std.mem.join(gpa, "\n\n", parts[0..returned]) catch text: {
            self.sendNoticeTo(agent, .err, "Out of memory; the queued prompts were lost");
            break :text "";
        };
        const items_slice = returned_items.toOwnedSlice(gpa) catch blk: {
            for (returned_items.items) |item| item.deinit(gpa);
            returned_items.deinit(gpa);
            break :blk &.{};
        };
        if (queueRefs(gpa, taken)) |refs| {
            self.clients.sendReturned(gpa, agent.id, refs, text, items_slice, to_serial);
        } else |_| {
            gpa.free(text);
            attachments.deinitSubmitted(gpa, items_slice);
            self.lose(agent, .prompts_returned);
        }
        for (taken) |queued| queued.prompt.deinit(gpa);
    }
    agent.queued.clearRetainingCapacity();
}

fn appendRebasedReturned(
    gpa: Allocator,
    out: *std.ArrayList(attachments.PromptAttachment),
    prompt: provider.Prompt,
    offset: u32,
) Allocator.Error!void {
    const converted = try attachments.toSubmitted(gpa, prompt.occurrences, prompt.payloads);
    defer gpa.free(converted);
    errdefer for (converted) |item| item.deinit(gpa);
    try out.ensureUnusedCapacity(gpa, converted.len);
    for (converted) |item| {
        var rebased = item;
        if (rebased.range) |range| rebased.range = attachments.rebaseRange(range, offset);
        out.appendAssumeCapacity(rebased);
    }
}

fn queueRefs(gpa: Allocator, queued: []const Queued) Allocator.Error![]const u32 {
    const refs = try gpa.alloc(u32, queued.len);
    for (refs, queued) |*ref, one| ref.* = one.ref;
    return refs;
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
    const cwd = self.core.rootCwd(self.core.gpa) catch return self.lose(self.rootAgent(), .session_updated);
    self.send(.{ .session_updated = .{ .cwd = cwd } });
}

fn canChangeDir(self: *Loop) bool {
    return !self.busy() and self.functions == 0 and self.deliveries == 0 and self.workers.idle() and
        self.clients.pending.items.len == 0 and !self.isRestarting();
}

const PreparedCwd = struct {
    session: *Session,
    cwd: []u8,
};

fn prepareCwd(self: *Loop, reply: Reply, agent: *Node, path: []const u8) ?PreparedCwd {
    const core = self.core;
    const gpa = core.gpa;
    if (!self.canChangeDir()) {
        self.fail(reply, .busy);
        return null;
    }
    const session = switch (agent.session.state) {
        .owned => |s| s,
        .borrowed => {
            self.fail(reply, .busy);
            return null;
        },
    };
    if (!self.load(agent)) {
        self.fail(reply, .busy);
        return null;
    }
    const cwd = std.Io.Dir.path.resolveAlloc(gpa, &.{ session.place.cwd, path }) catch {
        self.fail(reply, .busy);
        return null;
    };
    var buffer: [256]u8 = undefined;
    const dir = std.Io.Dir.cwd().openDir(core.io, cwd, .{}) catch |err| {
        gpa.free(cwd);
        const message = std.mem.print(&buffer, "{s}: {t}", .{ path, err }) catch "not a directory";
        self.failMessage(reply, .invalid, message);
        return null;
    };
    dir.close(core.io);
    return .{ .session = session, .cwd = cwd };
}

fn updateAgent(self: *Loop, reply: Reply, req: protocol.AgentUpdate) void {
    const core = self.core;
    const agent = self.agentWith(req.agent) orelse return self.fail(reply, .unknown_agent);
    const has_pick = req.model != null or req.level != null;
    const picked = if (has_pick)
        core.preparePick(agent.id, req.model, req.level) catch |err| return self.fail(reply, chooseErrorCode(err))
    else
        null;
    var title_copy: ?[]u8 = if (req.title) |title|
        core.gpa.dupe(u8, title) catch return self.fail(reply, .busy)
    else
        null;
    defer if (title_copy) |copy| core.gpa.free(copy);
    const prepared = if (req.cwd) |path| (self.prepareCwd(reply, agent, path) orelse return) else null;
    defer if (prepared) |p| core.gpa.free(p.cwd);

    var old_cwd: ?[]const u8 = null;
    if (prepared) |p| {
        old_cwd = p.session.place.cwd;
        var buffer: [256]u8 = undefined;
        p.session.enter(p.cwd) catch |err| {
            const label = req.cwd orelse "";
            const message = std.mem.print(&buffer, "{s}: {t}", .{ label, err }) catch "cannot change directory";
            return self.failMessage(reply, .invalid, message);
        };
    }
    if (title_copy != null or picked != null) {
        core.commitAgentUpdate(agent.id, title_copy, picked);
        title_copy = null;
    }
    if (req.title != null) self.refreshTitle(agent);
    self.finishAgentUpdate(reply, agent, req, prepared, old_cwd, picked);
}

fn finishAgentUpdate(
    self: *Loop,
    reply: Reply,
    agent: *Node,
    req: protocol.AgentUpdate,
    prepared: ?PreparedCwd,
    old_cwd: ?[]const u8,
    picked: ?Core.Selection,
) void {
    const is_root = agent.parent() == null;
    if (prepared != null) {
        self.refreshCwd(agent);
        if (is_root) self.disarmCacheWarm();
    }
    if (picked) |selected| {
        if (is_root) self.disarmCacheWarm();
        self.sendSelection(agent.id, selected);
        self.wakeHeld();
    }
    if (prepared != null or req.title != null or picked != null) {
        self.sendAgent(agent);
        if (prepared != null and is_root) self.sendSession();
    }
    self.answer(reply, .agent_update);
    self.syncIdleCompress(agent);
    if (prepared) |p| {
        if (old_cwd) |old| self.runChangeDirHooks(agent, p.session, old);
    }
}

fn runChangeDirHooks(self: *Loop, agent: *Node, session: *Session, old: []const u8) void {
    const core = self.core;
    if (!core.currentRegistry().hasChangeDirectory()) return;
    const change: DirectoryChange = .{ .old = old, .new = session.place.cwd };
    self.change_dir_abort.reset();
    self.moving = agent;
    self.workers.start(core.io, workChangeDirectory, .{ core, session, change, &self.change_dir_abort }) catch {
        self.moving = null;
        self.sendNoticeTo(agent, .err, "Cannot run the change_directory hooks");
    };
}

fn chooseErrorCode(err: Core.ChooseError) protocol.Response.Error.Code {
    return switch (err) {
        error.UnknownAgent => .unknown_agent,
        error.UnknownModel, error.AmbiguousModel, error.ProviderUnavailable => .unknown_model,
        error.NoModel => .no_model,
    };
}

/// Runs the `change_directory` hooks for an agent's move. Another `cwd`
/// update cannot run until they end, so `change` stays valid.
fn workChangeDirectory(core: *Core, session: *Session, change: DirectoryChange, abort: *const Latch) void {
    core.currentRegistry().changeDirectory(session.metadata(), change, abort, session.notifier());
    core.events.putUncancelable(core.io, .worked) catch unreachable;
}

fn clearClientSurfaceViews(self: *Loop, serial: u32) void {
    const gpa = self.core.gpa;
    const affected = self.core.surfaces.removeClientViews(gpa, serial) catch return;
    defer {
        for (affected) |id| gpa.free(id);
        gpa.free(affected);
    }
    for (affected) |id| self.queueSurfaceViewHook(id);
}

fn queueSurfaceViewHook(self: *Loop, id: []const u8) void {
    const core = self.core;
    if (self.ending or self.tree.stopping) return;
    if (!core.currentRegistry().hasSurfaceView()) return;
    for (self.surface_view_dirty.items) |queued| {
        if (std.mem.eql(u8, queued, id)) {
            self.pumpSurfaceViewHooks();
            return;
        }
    }
    const copy = core.gpa.dupe(u8, id) catch return;
    self.surface_view_dirty.append(core.gpa, copy) catch {
        core.gpa.free(copy);
        return;
    };
    self.pumpSurfaceViewHooks();
}

fn pumpSurfaceViewHooks(self: *Loop) void {
    const core = self.core;
    if (self.surface_view_busy or self.ending or self.tree.stopping) return;
    if (!core.currentRegistry().hasSurfaceView()) {
        for (self.surface_view_dirty.items) |id| core.gpa.free(id);
        self.surface_view_dirty.clearRetainingCapacity();
        return;
    }
    while (self.surface_view_dirty.items.len > 0) {
        const id = self.surface_view_dirty.orderedRemove(0);
        const views = (core.surfaces.viewsOf(core.gpa, id) catch {
            core.gpa.free(id);
            return;
        }) orelse {
            core.gpa.free(id);
            continue;
        };
        const notify: ?tools.Notify = switch (self.rootAgent().session.state) {
            .owned => |session| session.notifier(),
            .borrowed => null,
        };
        self.surface_view_abort.reset();
        self.surface_view_busy = true;
        self.workers.start(core.io, workSurfaceView, .{
            core,
            id,
            views,
            notify,
            &self.surface_view_abort,
        }) catch {
            self.surface_view_busy = false;
            core.gpa.free(id);
            tools.Runtime.SurfaceViewer.deinitSlice(core.gpa, views);
            return;
        };
        return;
    }
}

fn workSurfaceView(
    core: *Core,
    id: []const u8,
    views: []const tools.Runtime.SurfaceViewer,
    notify: ?tools.Notify,
    abort: *const Latch,
) void {
    defer core.events.putUncancelable(core.io, .surface_view_done) catch unreachable;
    defer core.gpa.free(id);
    defer tools.Runtime.SurfaceViewer.deinitSlice(core.gpa, views);
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const entered = core.enterSessionSnapshot(arena_state.allocator(), core.id) catch return;
    const seen = entered orelse return;
    defer core.leave(seen.place);
    const change: SurfaceViewChange = .{ .id = id, .views = views };
    core.currentRegistry().surfaceView(seen.metadata, change, abort, notify);
}

fn send(self: *Loop, message: protocol.Message) void {
    self.sendTo(self.rootAgent(), message);
}

/// Sends `message` as for `agent`: a message of its transcript or its
/// queue reaches its subscribers only.
fn sendTo(self: *Loop, agent: *const Node, message: protocol.Message) void {
    const sent: protocol.Message = if (message == .notice) .{ .notice = self.stamped(message.notice) } else message;
    self.clients.send(self.core.gpa, agent.id, sent);
}

/// `notice` with the current time, unless it already has a time.
fn stamped(self: *const Loop, notice: Notice) Notice {
    var copy = notice;
    if (copy.time == 0) copy.time = self.clock();
    return copy;
}

/// Sends a copy of `value` as a message of kind `tag` for `agent`.
fn sendCopy(self: *Loop, agent: *const Node, comptime tag: std.meta.Tag(protocol.Message), value: anytype) void {
    const copy = wire.own(@TypeOf(value), self.core.gpa, value) catch return self.lose(agent, tag);
    self.sendTo(agent, @unionInit(protocol.Message, @tagName(tag), copy));
}

/// Notes that a message of kind `tag` for `agent` was lost.
fn lose(self: *Loop, agent: *const Node, tag: std.meta.Tag(protocol.Message)) void {
    self.clients.lose(agent.id, tag);
}

fn respond(self: *Loop, reply: Reply, outcome: protocol.Response.Outcome) void {
    self.clients.respond(self.core.gpa, reply, outcome);
}

/// Subscribes the client to a live agent, or to every agent.
fn subscribe(self: *Loop, reply: Reply, sub: protocol.Subscription) void {
    const gpa = self.core.gpa;
    const peer = reply.to;
    const agent = if (sub.agent) |id| self.agentWith(id) orelse return self.fail(reply, .unknown_agent) else null;
    const selected: Clients.Events = if (sub.events) |list| .initMany(list) else .full;
    const added = if (self.clients.isSubscriber(peer.serial))
        selected.differenceWith(self.clients.selected(peer.serial, null))
    else
        selected;
    const kept = if (agent) |live| gpa.dupe(u8, live.id) catch return self.fail(reply, .busy) else null;
    self.clients.subscribe(gpa, .{
        .peer = peer,
        .agent = kept,
        .events = selected,
        .stream = sub.stream,
    }) catch return self.fail(reply, .busy);
    self.answer(reply, .subscribe);
    self.welcome(peer, added);
    self.catchUp(peer, agent);
    if (added.contains(.notice)) return;
    const id = if (agent) |live| live.id else null;
    const before = self.clients.focus(peer, null, self.clients.selected(peer.serial, id));
    defer self.clients.unfocus(before);
    self.sendUnseenTo(peer, if (id) |name| .{ .agent = name } else .every_agent);
}

/// Sends `peer` the current state of `agent`, or of every agent when null.
/// Unless `peer` is attached or attaching, also sends the turn state and
/// selection of each such agent, and the start of it and each agent below it.
fn catchUp(self: *Loop, peer: Peer, agent: ?*Node) void {
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    if (!self.clients.isAttached(peer)) {
        const id = if (agent) |one| one.id else null;
        const before = self.clients.focus(peer, null, self.clients.selected(peer.serial, id));
        defer self.clients.unfocus(before);
        var announced = self.tree.iterate();
        while (announced.next()) |each| {
            if (agent != null and each != agent) continue;
            if (self.core.selectionWith(each.id)) |chosen| self.announce(each.id, chosen);
        }
        var started = self.tree.iterate();
        while (started.next()) |each| {
            if (agent) |one| if (each != one and !isBelow(each, one)) continue;
            self.sendCopy(self.rootAgent(), .agent_started, snapshotOf(each));
        }
    }
    var all = self.tree.iterate();
    while (all.next()) |each| {
        if (agent != null and each != agent) continue;
        const before = self.clients.focus(peer, each.id, self.clients.selected(peer.serial, each.id));
        defer self.clients.unfocus(before);
        self.sendState(each);
    }
}

/// Sends the usage, the actions, the variables, and the queue of `agent`.
fn sendState(self: *Loop, agent: *Node) void {
    if (self.core.usageReport(agent.id)) |report| self.sendTo(agent, .{ .usage = report });
    self.sendActions(agent);
    if (self.core.agentVars(self.core.gpa, agent.id)) |all| {
        if (all.len > 0) self.sendTo(agent, .{ .agent_vars = .{ .text = all } }) else self.core.gpa.free(all);
    } else |_| self.lose(agent, .agent_vars);
    self.sendQueue(agent);
}

const max_replay_workers: u32 = 8;

/// Replays a live or ended agent's transcript on a worker task.
fn handleReplay(self: *Loop, reply: Reply, req: *const protocol.ReplayRequest) void {
    const core = self.core;
    const gpa = core.gpa;
    if (self.agentWith(req.agent)) |agent| {
        const no_journal = switch (agent.session.state) {
            .owned => |session| session.history_state.inner.loaded and session.journal == null,
            .borrowed => false,
        };
        if (no_journal) {
            self.answer(reply, .replay);
            const before = self.clients.focus(reply.to, agent.id, .full);
            defer self.clients.unfocus(before);
            self.send(.{ .replay_started = .{} });
            if (req.limit != 0) {
                const stream = self.clients.streamOf(reply.to.serial, agent.id) orelse req.stream;
                self.replayLiveState(agent, stream);
            }
            self.send(.{ .replay_ended = .{} });
            return;
        }
        if (self.replay_workers >= max_replay_workers) return self.fail(reply, .busy);
        const root = agent.parent() == null;
        const session = if (root) &core.root else core.sessionWith(agent.id) orelse
            return self.fail(reply, .unknown_agent);
        const task = self.createReplayTask(reply, agent.id, if (root) "" else agent.id, agent.number, req, true) catch
            return self.fail(reply, .busy);
        core.pinHistoryRead(session);
        task.session = session;
        self.workers.start(core.io, Core.runReplay, .{ core, task }) catch {
            task.session = null;
            core.endHistoryRead(session);
            task.deinit(gpa);
            return self.fail(reply, .busy);
        };
        self.replay_workers += 1;
        return;
    }
    const number = parseTreeNumber(core.id, req.agent) orelse return self.fail(reply, .unknown_agent);
    if (core.session_dir == null) return self.fail(reply, .unknown_agent);
    if (self.replay_workers >= max_replay_workers) return self.fail(reply, .busy);
    const task = self.createReplayTask(reply, req.agent, req.agent, number, req, false) catch
        return self.fail(reply, .busy);
    self.workers.start(core.io, Core.runReplay, .{ core, task }) catch {
        task.deinit(gpa);
        return self.fail(reply, .busy);
    };
    self.replay_workers += 1;
}

fn createReplayTask(
    self: *Loop,
    reply: Reply,
    agent_id: []const u8,
    call_id_prefix: []const u8,
    number: ?u32,
    req: *const protocol.ReplayRequest,
    live: bool,
) Allocator.Error!*Core.ReplayTask {
    const gpa = self.core.gpa;
    const task = try gpa.create(Core.ReplayTask);
    task.* = .{
        .arena = .init(gpa),
        .reply = reply,
        .range = .{ .from = req.from, .to = req.to, .limit = req.limit },
        .stream = req.stream,
        .tail = live and req.to == null and req.limit != 0,
        .abort = &self.replay_abort,
        .number = number,
    };
    errdefer task.deinit(gpa);
    const arena = task.arena.allocator();
    task.agent = try arena.dupe(u8, agent_id);
    task.call_id_prefix = if (call_id_prefix.len == 0)
        ""
    else if (std.mem.eql(u8, call_id_prefix, agent_id))
        task.agent
    else
        try arena.dupe(u8, call_id_prefix);
    return task;
}

fn liveJournal(self: *const Loop, agent: *const Node) ?*Journal {
    switch (agent.session.state) {
        .owned => |session| if (!session.history_state.inner.loaded) return null,
        .borrowed => {},
    }
    return if (agent.parent() == null) self.core.root.journal else agent.journal;
}

fn atReplayTail(task: *const Core.ReplayTask) bool {
    const page = task.page orelse return task.tail;
    return task.tail and page.to == page.last;
}

fn unpinReplay(self: *Loop, task: *Core.ReplayTask) void {
    if (task.session) |session| {
        task.session = null;
        self.core.endHistoryRead(session);
    }
}

fn releaseReplay(self: *Loop, task: *Core.ReplayTask) void {
    self.unpinReplay(task);
    task.deinit(self.core.gpa);
}

fn settleReplayFrontier(self: *Loop, task: *Core.ReplayTask, agent: *Node) ?bool {
    if (!task.opened_source) return false;
    const journal = self.liveJournal(agent) orelse return false;
    if (atReplayTail(task)) {
        const missed_transcript = if (journal.last_transcript_id) |transcript_id|
            if (task.worker_leaf) |seen| transcript_id > seen else true
        else
            false;
        if (missed_transcript) {
            if (self.ending or self.replay_abort.isSet()) return null;
            self.retryReplay(task, agent);
            return true;
        }
        if (journal.leaf) |leaf| {
            if (task.page) |*page| {
                const old_last = page.last;
                page.last = leaf;
                if (page.to == old_last) page.to = leaf;
            }
        }
        return false;
    }
    if (journal.leaf) |leaf| {
        if (task.page) |*page| {
            page.last = @max(page.last orelse leaf, leaf);
        }
    }
    return false;
}

fn finishReplay(self: *Loop, task: *Core.ReplayTask) void {
    const gpa = self.core.gpa;
    self.workers.ended();
    assert(self.replay_workers > 0);
    self.replay_workers -= 1;
    task.passes += 1;

    if (self.clients.connection(task.reply.to.serial) == null) return self.releaseReplay(task);
    if (task.err) |err| {
        if (err == error.UnknownAgent) {
            self.fail(task.reply, .unknown_agent);
            return self.releaseReplay(task);
        }
        if (err == error.Canceled or self.ending) {
            self.fail(task.reply, .busy);
            return self.releaseReplay(task);
        }
    } else if (self.ending) {
        self.fail(task.reply, .busy);
        return self.releaseReplay(task);
    }

    const live_agent = self.agentWith(task.agent);
    if (task.err == null) if (live_agent) |agent| {
        const settled = self.settleReplayFrontier(task, agent) orelse {
            self.fail(task.reply, .busy);
            return self.releaseReplay(task);
        };
        if (settled) return;
    };

    defer self.releaseReplay(task);
    self.answer(task.reply, .replay);
    const before = self.clients.focus(task.reply.to, task.agent, .full);
    defer self.clients.unfocus(before);
    if (task.err) |err| {
        task.clearMessages(gpa);
        task.page = null;
        task.worker_leaf = null;
        self.cannotReplay(err);
    }
    const page = task.page orelse protocol.ReplayPage{};
    self.send(.{ .replay_started = page });
    for (task.messages.items) |message| self.send(message);
    task.messages.clearRetainingCapacity();
    if (live_agent) |agent| {
        if (task.range.limit != 0 and page.to == page.last) {
            const stream = self.clients.streamOf(task.reply.to.serial, agent.id) orelse task.stream;
            self.replayLiveState(agent, stream);
        }
    }
    self.unpinReplay(task);
    self.send(.{ .replay_ended = page });
}

fn retryReplay(self: *Loop, task: *Core.ReplayTask, agent: *Node) void {
    const core = self.core;
    const gpa = core.gpa;
    const root = agent.parent() == null;
    const session = if (root) &core.root else core.sessionWith(agent.id) orelse {
        self.fail(task.reply, .unknown_agent);
        return self.releaseReplay(task);
    };
    if (task.worker_leaf != null and task.bytes < Core.max_replay_delta_bytes) {
        task.after_id = task.worker_leaf;
    } else {
        task.clearMessages(gpa);
        task.hidden.clearRetainingCapacity();
        task.after_id = null;
        task.page = null;
        task.worker_leaf = null;
    }
    task.err = null;
    if (task.session == null) {
        core.pinHistoryRead(session);
        task.session = session;
    } else {
        assert(task.session == session);
    }
    self.workers.start(core.io, Core.runReplay, .{ core, task }) catch {
        self.fail(task.reply, .busy);
        return self.releaseReplay(task);
    };
    self.replay_workers += 1;
}

const max_search_workers: u32 = 4;

fn startSearch(self: *Loop, reply: Reply, req: protocol.SearchRequest) void {
    const core = self.core;
    if (req.limit == 0 or req.limit > protocol.SearchRequest.max_limit) return self.fail(reply, .invalid);
    if (req.text.len > protocol.SearchRequest.max_text_bytes) return self.fail(reply, .invalid);
    if (req.kinds) |kinds| if (kinds.len == 0) return self.fail(reply, .invalid);
    if (req.agent) |id| if (!self.hasTranscript(id)) return self.fail(reply, .unknown_agent);
    if (self.search_workers >= max_search_workers) return self.fail(reply, .busy);
    const task = self.createSearchTask(reply, req) catch |err| return switch (err) {
        error.Invalid => self.fail(reply, .invalid),
        error.OutOfMemory => self.fail(reply, .busy),
    };
    self.workers.start(core.io, Core.runSearch, .{ core, task }) catch {
        task.deinit(core.gpa);
        return self.fail(reply, .busy);
    };
    self.search_workers += 1;
}

fn createSearchTask(
    self: *Loop,
    reply: Reply,
    req: protocol.SearchRequest,
) error{ Invalid, OutOfMemory }!*Core.SearchTask {
    const gpa = self.core.gpa;
    const task = try gpa.create(Core.SearchTask);
    task.* = .{ .arena = .init(gpa), .reply = reply, .limit = req.limit, .abort = &self.search_abort };
    errdefer task.deinit(gpa);
    const arena = task.arena.allocator();
    task.query = .{
        .kinds = if (req.kinds) |kinds| .initMany(kinds) else .full,
        .text = try arena.dupe(u8, req.text),
        .tool = if (req.tool) |tool| try arena.dupe(u8, tool) else null,
        .since = req.since,
        .until = req.until,
    };
    if (req.before) |cursor| task.cursor = try .parse(arena, cursor);
    if (req.agent) |id| {
        task.numbers = try arena.dupe(u32, &.{parseTreeNumber(self.core.id, id) orelse 0});
        return task;
    }
    task.every_agent = true;
    self.tree.lockPointers();
    defer self.tree.unlockPointers();
    var numbers: std.ArrayList(u32) = .empty;
    var all = self.tree.iterate();
    while (all.next()) |agent| try numbers.append(arena, agent.number);
    task.numbers = numbers.items;
    return task;
}

/// Whether the agent `id` runs or left a file.
fn hasTranscript(self: *Loop, id: []const u8) bool {
    if (self.agentWith(id) != null) return true;
    const file = self.agentFile(id) orelse self.agentGzipFile(id) orelse return false;
    file.close(self.core.io);
    return true;
}

/// A new handle to the file of the child agent `id` of this tree. Null when
/// none exists.
fn agentFile(self: *Loop, id: []const u8) ?std.Io.File {
    const core = self.core;
    const dir = core.session_dir orelse return null;
    const number = parseTreeNumber(core.id, id) orelse return null;
    var path_buf: [Journal.id_len + 32]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/agents/{d}.jsonl", .{ core.id, number }) catch return null;
    return dir.openFile(self.core.io, path, .{ .mode = .read_only }) catch null;
}

fn agentGzipFile(self: *Loop, id: []const u8) ?std.Io.File {
    const core = self.core;
    const dir = core.session_dir orelse return null;
    const number = parseTreeNumber(core.id, id) orelse return null;
    var path_buf: [Journal.id_len + 36]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/agents/{d}.jsonl.gz", .{ core.id, number }) catch return null;
    return dir.openFile(self.core.io, path, .{ .mode = .read_only }) catch null;
}

fn sendNotice(self: *Loop, kind: Notice.Kind, text: []const u8) void {
    const notice = Notice.initPlain(self.core.gpa, kind, text) catch return self.lose(self.rootAgent(), .notice);
    self.send(.{ .notice = notice });
}

fn sendNoticeTo(self: *Loop, agent: *const Node, kind: Notice.Kind, text: []const u8) void {
    const gpa = self.core.gpa;
    var notice = Notice.initPlain(gpa, kind, text) catch return self.lose(agent, .notice);
    const about = listOf(gpa, agent.id) catch {
        notice.content.deinit(gpa);
        return self.lose(agent, .notice);
    };
    notice.agents = about;
    self.sendTo(agent, .{ .notice = notice });
}

/// A list that holds a copy of `id`.
fn listOf(gpa: Allocator, id: []const u8) Allocator.Error![]const []const u8 {
    const list = try gpa.alloc([]const u8, 1);
    errdefer gpa.free(list);
    list[0] = try gpa.dupe(u8, id);
    return list;
}

fn clearWarmCancel(self: *Loop) void {
    if (self.warmer.cancel) |cancel| {
        cancel.release(self.core.gpa);
        self.warmer.cancel = null;
    }
}

fn disarmCacheWarm(self: *Loop) void {
    self.warmer.generation +%= 1;
    if (self.warmer.cancel) |cancel| {
        cancel.cancel(self.core.io);
        cancel.release(self.core.gpa);
        self.warmer.cancel = null;
    }
    self.warmer.phase = .idle;
    self.warmer.reason = null;
    self.warmer.next_fire_ns = 0;
    self.syncIdleCompress(self.rootAgent());
}

fn cacheInfo(self: *Loop, agent: *const Node) ?protocol.CacheInfo {
    if (agent.parent() != null) return null;
    const settings = self.core.currentCacheWarm();
    const model: ?*const models.Entry = if (self.core.readyModel(&self.core.root)) |ready| ready.entry else null;
    const interval_s: ?u32 = if (model) |entry| blk: {
        const iv = cache.pingInterval(cache.effectiveTtl(entry));
        break :blk if (iv > 0) iv else null;
    } else null;
    var state = self.warmer.phase;
    var reason = self.warmer.reason;
    if (state == .idle) {
        if (model) |entry| {
            if (cache.modelIneligibleReason(settings, entry)) |why| {
                state = .unavailable;
                reason = why;
            }
        }
    }
    const next_in_s: ?u32 = if (state == .waiting and self.warmer.next_fire_ns > 0) blk: {
        const now_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
        const rem_ns = @max(@as(i96, 0), self.warmer.next_fire_ns - now_ns);
        break :blk @intCast(@min(@divFloor(rem_ns, std.time.ns_per_s), std.math.maxInt(u32)));
    } else null;
    return .{
        .warming = .{
            .state = state,
            .interval_s = interval_s,
            .next_in_s = next_in_s,
            .pings = self.warmer.total_pings,
            .cost_usd = self.warmer.total_cost_usd,
            .reason = reason,
        },
    };
}

fn warmElapsedSeconds(self: *const Loop) u64 {
    const now_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    const elapsed_ns = @max(@as(i96, 0), now_ns - self.warmer.idle_since_ns);
    return @intCast(@divFloor(elapsed_ns, std.time.ns_per_s));
}

fn armCacheWarm(self: *Loop, root: *Node) void {
    self.disarmCacheWarm();
    if (self.ending or self.restart_pending or self.tree.stopping) return;
    if (self.clients.uis.items.len == 0) return;
    if (root.isActive() or root.compacting) return;
    const session = switch (root.session.state) {
        .owned => |s| s,
        .borrowed => return,
    };
    const messages = session.history_state.inner.history.items(.message);
    if (messages.len == 0) return;
    switch (messages[messages.len - 1]) {
        .assistant => |said| if (said.tool_calls.len > 0) return,
        else => return,
    }
    if (session.last_prefix_tokens == 0) return;
    if (session.last_prompt.system.len == 0 and session.last_prompt.tools.count() == 0) return;
    self.warmer.idle_since_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    self.warmer.prefix_tokens = session.last_prefix_tokens;
    self.warmer.spent_usd = 0;
    self.scheduleCacheWarm();
}

fn scheduleCacheWarm(self: *Loop) void {
    if (self.ending or self.restart_pending or self.tree.stopping) return;
    if (self.clients.uis.items.len == 0) return;
    const root = self.rootAgent();
    if (root.isActive() or root.compacting) return;
    const session = switch (root.session.state) {
        .owned => |s| s,
        .borrowed => return,
    };
    const core = self.core;
    const ready = core.readyModel(session) orelse return;
    const wait_s = switch (cache.evaluate(
        core.currentCacheWarm(),
        ready.entry,
        self.warmer.prefix_tokens,
        self.warmElapsedSeconds(),
        self.warmer.spent_usd,
    )) {
        .wait => |seconds| seconds,
        .stopped => |why| {
            self.warmer.phase = .stopped;
            self.warmer.reason = why;
            self.warmer.next_fire_ns = 0;
            self.syncIdleCompress(self.rootAgent());
            return;
        },
        .unavailable => |why| {
            self.warmer.phase = .unavailable;
            self.warmer.reason = why;
            self.warmer.next_fire_ns = 0;
            self.syncIdleCompress(self.rootAgent());
            return;
        },
    };
    assert(self.warmer.cancel == null);
    const cancel = Core.WarmCancel.create(core.gpa) catch return;
    self.warm_workers.start(core.io, Core.warmWaitWorker, .{
        core,
        self.warmer.generation,
        wait_s,
        cancel,
    }) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        return;
    };
    self.warmer.cancel = cancel;
    self.warmer.phase = .waiting;
    self.warmer.reason = null;
    self.warmer.next_fire_ns = std.Io.Clock.awake.now(core.io).nanoseconds +
        @as(i96, wait_s) * std.time.ns_per_s;
    self.syncIdleCompress(self.rootAgent());
}

fn onWarmFired(self: *Loop, generation: u64, canceled: bool) void {
    self.warm_workers.ended();
    if (generation != self.warmer.generation) return;
    self.clearWarmCancel();
    self.warmer.next_fire_ns = 0;
    if (canceled or self.ending or self.restart_pending or self.tree.stopping or
        self.clients.uis.items.len == 0)
    {
        self.warmer.phase = .idle;
        return;
    }
    const root = self.rootAgent();
    if (root.isActive() or root.compacting) {
        self.warmer.phase = .idle;
        return;
    }
    const session = switch (root.session.state) {
        .owned => |s| s,
        .borrowed => {
            self.warmer.phase = .idle;
            return;
        },
    };
    const ready = self.core.readyModel(session) orelse {
        self.warmer.phase = .idle;
        return;
    };
    switch (cache.evaluateAt(
        self.core.currentCacheWarm(),
        ready.entry,
        self.warmer.prefix_tokens,
        self.warmElapsedSeconds(),
        self.warmer.spent_usd,
    )) {
        .wait => self.dispatchWarmPing(generation, ready, session),
        .stopped => |why| {
            self.warmer.phase = .stopped;
            self.warmer.reason = why;
            self.syncIdleCompress(self.rootAgent());
        },
        .unavailable => |why| {
            self.warmer.phase = .unavailable;
            self.warmer.reason = why;
            self.syncIdleCompress(self.rootAgent());
        },
    }
}

fn dispatchWarmPing(self: *Loop, generation: u64, ready: Core.ReadyModel, session: *const Session) void {
    assert(self.warmer.cancel == null);
    const core = self.core;
    const cancel = Core.WarmCancel.create(core.gpa) catch {
        self.warmer.phase = .idle;
        return;
    };
    const task = Core.WarmTask.create(
        core.gpa,
        generation,
        ready,
        session.last_prompt.system,
        session.last_prompt.system_static_len,
        session.last_prompt.tools,
        session.history_state.inner.history.items(.message),
        core.id,
        cancel,
    ) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        self.warmer.phase = .idle;
        return;
    };
    self.warm_workers.start(core.io, Core.warmPingWorker, .{ core, task }) catch {
        task.destroy(core.gpa);
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        self.warmer.phase = .idle;
        return;
    };
    self.warmer.cancel = cancel;
    self.warmer.phase = .pinging;
    self.warmer.reason = null;
}

fn onWarmPinged(self: *Loop, result: Core.WarmResult) void {
    self.warm_workers.ended();
    if (result.usage) |usage| if (result.model_name.len > 0) {
        switch (self.rootAgent().session.state) {
            .owned => |session| session.recordWarmUsage(result.model_name, result.context_window, usage),
            .borrowed => {},
        }
    };
    if (!result.failed and !result.canceled) {
        self.warmer.total_pings += 1;
        if (result.usage) |usage| if (result.cost) |prices| {
            const ping_usd = meter.cost(prices, usage);
            if (std.math.isFinite(ping_usd) and ping_usd > 0) {
                self.warmer.total_cost_usd += ping_usd;
            }
        };
    }
    if (result.generation != self.warmer.generation) return;
    self.clearWarmCancel();
    if (result.canceled or self.ending or self.restart_pending or self.tree.stopping) {
        self.warmer.phase = .idle;
        return;
    }
    if (result.failed) {
        self.warmer.phase = .stopped;
        self.warmer.reason = .failed;
        self.syncIdleCompress(self.rootAgent());
        return;
    }
    const usage = result.usage orelse {
        self.warmer.phase = .stopped;
        self.warmer.reason = .cache_miss;
        self.syncIdleCompress(self.rootAgent());
        return;
    };
    if (!cache.cacheStayedWarm(self.warmer.prefix_tokens, usage)) {
        self.warmer.phase = .stopped;
        self.warmer.reason = .cache_miss;
        self.syncIdleCompress(self.rootAgent());
        return;
    }
    if (result.cost) |prices| {
        const ping_usd = meter.cost(prices, usage);
        if (std.math.isFinite(ping_usd) and ping_usd > 0) self.warmer.spent_usd += ping_usd;
    }
    self.scheduleCacheWarm();
}

fn clearQuiescentGrace(self: *Loop) void {
    if (self.quiescent_grace.cancel) |cancel| {
        cancel.release(self.core.gpa);
        self.quiescent_grace.cancel = null;
    }
}

fn disarmQuiescentGrace(self: *Loop) void {
    self.quiescent_grace.generation +%= 1;
    if (self.quiescent_grace.cancel) |cancel| {
        cancel.cancel(self.core.io);
        cancel.release(self.core.gpa);
        self.quiescent_grace.cancel = null;
    }
}

fn armQuiescentGrace(self: *Loop) void {
    if (self.quiescent_grace.cancel != null or self.quiescent_abort.isSet() or self.quiescent_workers.idle()) return;
    const core = self.core;
    self.quiescent_grace.generation +%= 1;
    const cancel = Core.WarmCancel.create(core.gpa) catch {
        self.quiescent_abort.set(core.io);
        return;
    };
    self.idle_group.concurrent(core.io, Core.quiescentGraceWorker, .{
        core,
        self.quiescent_grace.generation,
        quiescent_grace_ns,
        cancel,
    }) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        self.quiescent_abort.set(core.io);
        return;
    };
    self.quiescent_grace.cancel = cancel;
}

fn clearIdleCancel(self: *Loop) void {
    if (self.idle_timer.cancel) |cancel| {
        cancel.release(self.core.gpa);
        self.idle_timer.cancel = null;
    }
}

fn disarmIdleCompress(self: *Loop) void {
    self.idle_timer.generation +%= 1;
    self.idle_timer.due_ns = 0;
    if (self.idle_timer.cancel) |cancel| {
        cancel.cancel(self.core.io);
        cancel.release(self.core.gpa);
        self.idle_timer.cancel = null;
    }
}

fn agentHasPlainJournal(self: *const Loop, agent: *const Node) bool {
    const core = self.core;
    const dir = core.session_dir orelse return false;
    if (agent.parent() == null) {
        return if (core.root.journal) |journal| journal.isPlainFile() else false;
    }
    if (agent.journal) |journal| {
        if (journal.hasFile()) return journal.isPlainFile();
    }
    var path_buf: [Journal.id_len + 32]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/agents/{d}.jsonl", .{ core.id, agent.number }) catch return false;
    _ = dir.statFile(core.io, path, .{}) catch return false;
    return true;
}

fn canIdleCompress(self: *const Loop, agent: *const Node) bool {
    if (self.core.idle_compress_s == 0) return false;
    if (self.ending or self.restart_pending or self.tree.stopping) return false;
    if (self.core.session_dir == null) return false;
    if (agent.session.state != .owned) return false;
    if (!agent.machine().quiescent() or agent.compacting) return false;
    if (agent.parent() == null and (self.warmer.phase == .waiting or self.warmer.phase == .pinging)) {
        return false;
    }
    return self.agentHasPlainJournal(agent);
}

fn updateAgentIdleDue(self: *const Loop, agent: *Node, now_ns: i96) void {
    if (self.canIdleCompress(agent)) {
        if (agent.idle_compress_due_ns == 0) {
            agent.idle_compress_due_ns = now_ns +
                @as(i96, self.core.idle_compress_s) * std.time.ns_per_s;
        }
    } else {
        agent.idle_compress_due_ns = 0;
    }
}

fn syncIdleCompress(self: *Loop, agent: *Node) void {
    const now_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    self.updateAgentIdleDue(agent, now_ns);
    self.rescheduleIdleCompress();
}

fn syncAllIdleCompress(self: *Loop) void {
    const now_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    var all = self.tree.iterate();
    while (all.next()) |agent| self.updateAgentIdleDue(agent, now_ns);
    self.rescheduleIdleCompress();
}

fn rescheduleIdleCompress(self: *Loop) void {
    if (self.ending or self.restart_pending or self.tree.stopping or self.core.idle_compress_s == 0) {
        self.disarmIdleCompress();
        return;
    }
    var earliest_ns: i96 = 0;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        const due = agent.idle_compress_due_ns;
        if (due != 0 and (earliest_ns == 0 or due < earliest_ns)) {
            earliest_ns = due;
        }
    }
    if (earliest_ns == 0) {
        self.disarmIdleCompress();
        return;
    }
    if (self.idle_timer.cancel != null and self.idle_timer.due_ns == earliest_ns) return;
    self.disarmIdleCompress();
    const core = self.core;
    const now_ns = std.Io.Clock.awake.now(core.io).nanoseconds;
    const rem_ns: u64 = if (earliest_ns > now_ns) @intCast(earliest_ns - now_ns) else 0;
    const cancel = Core.WarmCancel.create(core.gpa) catch return;
    self.idle_group.concurrent(core.io, Core.idleCompressWaitWorker, .{
        core,
        self.idle_timer.generation,
        rem_ns,
        cancel,
    }) catch {
        cancel.release(core.gpa);
        cancel.release(core.gpa);
        return;
    };
    self.idle_timer.cancel = cancel;
    self.idle_timer.due_ns = earliest_ns;
}

fn allQuiescent(self: *Loop) bool {
    if (self.core.jobs.running() != 0) return false;
    if (self.functions != 0 or !self.workers.idle() or
        !self.quiescent_workers.idle() or self.deliveries != 0)
    {
        return false;
    }
    if (self.clients.pending.items.len != 0) return false;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.session.state != .owned) return false;
        if (!agent.machine().quiescent() or agent.compacting) return false;
        if (agent.pending_records.items.len != 0) return false;
    }
    return true;
}

fn compressAgentJournal(self: *Loop, agent: *Node) bool {
    const core = self.core;
    const dir = core.session_dir orelse return false;
    if (agent.parent() == null) {
        const journal = core.root.journal orelse return false;
        var path_buf: [Journal.id_len + Journal.extension.len]u8 = undefined;
        const path = std.mem.print(&path_buf, "{s}" ++ Journal.extension, .{core.id}) catch return false;
        return journal.compressInPlace(core.gpa, dir, path) catch false;
    }
    if (agent.journal) |journal| {
        if (journal.isPlainFile()) {
            var path_buf: [Journal.id_len + 32]u8 = undefined;
            const path = std.mem.print(
                &path_buf,
                "{s}/agents/{d}" ++ Journal.extension,
                .{ core.id, agent.number },
            ) catch return false;
            return journal.compressInPlace(core.gpa, dir, path) catch false;
        }
    }
    return Journal.compressAgentFile(core.gpa, core.io, dir, core.id, agent.number) catch false;
}

fn onIdleCompressFired(self: *Loop, generation: u64) void {
    if (generation != self.idle_timer.generation) return;
    self.clearIdleCancel();
    self.idle_timer.due_ns = 0;
    if (self.ending or self.restart_pending or self.tree.stopping) return;

    if (self.allQuiescent()) self.flushSurfaces();
    const now_ns = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    var compressed_any = false;
    var all = self.tree.iterate();
    while (all.next()) |agent| {
        if (agent.idle_compress_due_ns == 0 or agent.idle_compress_due_ns > now_ns) continue;
        agent.idle_compress_due_ns = 0;
        if (!self.canIdleCompress(agent)) continue;
        if (agent.session.require().readingHistory()) {
            agent.idle_compress_due_ns = now_ns + @as(i96, self.core.idle_compress_s) * std.time.ns_per_s;
            continue;
        }
        if (self.compressAgentJournal(agent)) compressed_any = true;
    }
    if (compressed_any and self.allQuiescent()) {
        if (self.core.session_dir) |dir| {
            // ziglint-ignore: Z026 -- best-effort idle artifact pruning
            _ = Journal.pruneArtifacts(self.core.gpa, self.core.io, dir, self.core.id) catch {};
            // ziglint-ignore: Z026 -- best-effort idle artifact compression
            Journal.compressIdleArtifacts(self.core.gpa, self.core.io, dir, self.core.id) catch {};
        }
    }
    self.rescheduleIdleCompress();
}

const testing = std.testing;

fn work(io: std.Io, done: *std.Io.Event) void {
    done.set(io);
}

test "a worker counts as working until it tells that it ended" {
    var workers: Workers = .{};
    var done: std.Io.Event = .unset;
    try workers.start(testing.io, work, .{ testing.io, &done });
    var awaited = false;
    defer if (!awaited) workers.await(testing.io);
    try testing.expect(!workers.idle());
    try done.wait(testing.io);
    try testing.expect(!workers.idle());
    workers.ended();
    try testing.expect(workers.idle());
    workers.await(testing.io);
    awaited = true;
}

test "returned prompts join in order, and an allocation failure leaves both values usable" {
    const Joined = struct {
        fn prompts(
            gpa: Allocator,
            text: []const u8,
            data: []const u8,
            range: ?attachments.ByteRange,
        ) !Clients.ReturnedPrompts {
            const owned_text = try gpa.dupe(u8, text);
            errdefer gpa.free(owned_text);
            const items: []const attachments.PromptAttachment = &.{.{
                .range = range,
                .kind = .{ .image = .{ .media_type = "image/png", .data = data } },
            }};
            return .{ .text = owned_text, .items = try attachments.dupeSubmitted(gpa, items) };
        }

        fn check(gpa: Allocator) !void {
            const joined = joined: {
                const first = try prompts(gpa, "é @x", "a", .{ .start = 3, .end = 5 });
                errdefer first.deinit(gpa);
                const second = try prompts(gpa, "two", "b", .{ .start = 0, .end = 3 });
                errdefer second.deinit(gpa);
                break :joined try Clients.ReturnedPrompts.join(gpa, first, second);
            };
            defer joined.deinit(gpa);
            try testing.expectEqualStrings("é @x\n\ntwo", joined.text);
            try testing.expectEqual(@as(usize, 2), joined.items.len);
            try testing.expectEqualStrings("a", joined.items[0].kind.image.data);
            try testing.expectEqual(attachments.ByteRange{ .start = 3, .end = 5 }, joined.items[0].range.?);
            try testing.expectEqualStrings("b", joined.items[1].kind.image.data);
            try testing.expectEqual(attachments.ByteRange{ .start = 7, .end = 10 }, joined.items[1].range.?);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Joined.check, .{});
}

test "a client gets only the content that it accepts, or no message when memory runs out" {
    const Filtered = struct {
        fn check(gpa: Allocator) !void {
            const peer: Peer = .{ .serial = 1, .outbox = undefined };
            var uis = [_]Clients.Ui{.{ .peer = peer, .name = "tui", .accept = &.{"text/markdown"} }};
            const clients: Clients = .{ .uis = .fromOwnedSlice(&uis) };
            const body: tools.content.Body = &.{.{ .bundle = .{ .entries = &.{
                .{ .mime = "text/plain", .value = .{ .text = "plain" } },
                .{ .mime = "text/html", .value = .{ .text = "<b>html</b>" } },
            } } }};
            const copy = try clients.cloneFiltered(gpa, peer, .{ .display = .{ .parts = body, .time = 1 } });
            defer copy.deinit(gpa);
            const entries = copy.display.parts[0].bundle.entries;
            try testing.expectEqual(1, entries.len);
            try testing.expectEqualStrings("text/plain", entries[0].mime);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Filtered.check, .{});
}

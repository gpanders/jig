//! The state of the scheduler task. No other task can reach it.

const std = @import("std");

const provider = @import("../provider.zig");
const trace = @import("../trace.zig");
const models = @import("../models.zig");
const protocol = @import("../protocol.zig");
const ui_status = @import("../ui/status.zig");
const actions = @import("../ui/actions.zig");
const dialogs = @import("../ui/dialog.zig");
const sessions = @import("../sessions.zig");
const tools = @import("../tools.zig");
const compaction = @import("../compaction.zig");
const wire = @import("../wire.zig");
const Notice = protocol.core.Notice;
const Request = protocol.ui.Request;
const UiSink = protocol.Sink(protocol.core.Message, .blocking);

const Agent = @import("agent.zig").Agent;
const Outbox = @import("Outbox.zig");
const Session = @import("Session.zig");
const Run = @import("Run.zig");

const Scheduler = @This();

agent: *Agent,
/// The outbox of the attached UI.
ui: ?*Outbox = null,
/// Whether the messages that the scheduler sends now count toward the limit
/// of the outbox.
budget: Outbox.Budget = .limited,
/// The writers of outboxes that have not reported `ended`.
writers: u32 = 0,
/// The outbox whose writer sends the response to a restart, after which
/// the restart runs.
restarting: ?Restarting = null,
/// Prompts queued for the next request.
queued: std.ArrayList([]const u8),
/// Active prompt run or compaction.
running: bool = false,
/// The root session's run.
root: SessionContext,
/// The subagents' runs.
children: std.ArrayList(*SessionContext) = .empty,
/// The root session's reply so far, as sent to the UI, for a replay.
streaming: Streaming = .{},
/// Pending model's full name as selected when the run started. Replacing it
/// before its catalog loads counts as the model disappearing.
waited: ?[]const u8 = null,
/// A worker writes a summary.
compacting: bool = false,
stopping: bool = false,
/// The agent stops. The scheduler ends once its work ended.
ending: bool = false,
/// The worker tasks that the scheduler started (runs, jobs, painting, and UI attach).
workers: std.Io.Group = .init,
/// The workers that have not told that they ended.
working: u32 = 0,
/// A worker evaluates the functions in the options of the UI.
painting: bool = false,
/// The state changed while a worker painted.
paint_again: bool = false,
/// When a value of a function in the options may change, so the scheduler
/// paints again.
refresh_at: ?std.Io.Clock.Timestamp = null,
/// The options of the attached UI with their functions. Null when they
/// hold none.
option_functions: ?[]const u8 = null,
/// The options that the attached UI has.
shown_options: []const u8 = "",
/// The functions of keys that run.
keys: u32 = 0,
/// The replies that handlers of dialogs, other than those of the agent, have
/// not handled yet.
deliveries: u32 = 0,
/// Currently running tool call as shown to the UI, with its action names.
call: ?RunningCall = null,
/// Cached extension actions, refreshed at startup and on `.rebound`.
custom_actions: []actions.Available = &.{},
/// The dialogs that are open, oldest first.
open_dialogs: std.ArrayList(OpenDialog) = .empty,
/// The user interrupted the last run, so events wait for their next prompt.
waiting_for_user: bool = false,
/// Events for the model. They go into the history before the next request.
pending_events: std.ArrayList(provider.Event) = .empty,
/// The notices that came while no UI was attached, for the next one.
unseen: std.ArrayList(Notice) = .empty,
/// Prompts that an interrupt returned while no UI was attached, for the next one.
returned: ?[]const u8 = null,
display: ui_status.ActivityDisplay = .{},
/// The text of the activity of the run, as a tool set it. Null for "Working".
activity_text: ?[]const u8 = null,
catalog: Agent.CatalogState = .idle,
/// When the shown activity may change.
tick_at: ?std.Io.Clock.Timestamp = null,
/// The UI whose ui_attach hooks run.
pending: ?PendingAttach = null,
/// Tells an attach from the attaches before it.
attach_seq: u32 = 0,

/// Pending attach waiting on `ui_attach` hooks. Its outbox holds the
/// messages for the UI until the response goes first.
const PendingAttach = struct {
    id: protocol.RequestId,
    outbox: *Outbox,
    session: protocol.core.Session,
};

const Restarting = struct {
    seq: u32,
    /// The UI refused a message, so it may not have the response.
    refused: bool = false,
};

pub const Reply = struct { id: protocol.RequestId, to: UiSink };

/// The scheduler's state for one session's run.
pub const SessionContext = struct {
    /// Null while a worker holds the session.
    session: ?*Session,
    run: ?Run = null,
    /// Waits until a subagent's run ends. Null for the root session.
    spawn: ?*Agent.Spawn = null,
};

const Streaming = struct {
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// `tool_call` messages.
    calls: std.ArrayList(protocol.core.Message) = .empty,

    fn clear(self: *Streaming, gpa: std.mem.Allocator) void {
        self.thinking.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        for (self.calls.items) |call| call.deinit(gpa);
        self.calls.clearRetainingCapacity();
    }

    fn deinit(self: *Streaming, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.thinking.deinit(gpa);
        self.text.deinit(gpa);
        self.calls.deinit(gpa);
        self.* = undefined;
    }
};

/// A session that a worker gives back, and the context it came from.
pub const Returned = struct { context: *SessionContext, session: *Session };

/// A worker's answer to one of the returned session's jobs.
pub const Answer = struct { returned: Returned, event: Run.Event };

const OpenDialog = struct { id: u32, handler: Agent.DialogHandler };

const max_unseen = 16;

const RunningCall = struct {
    id: []const u8,
    /// Named `tool.action`.
    actions: []const actions.Available,

    fn deinit(self: RunningCall, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        actions.freeList(gpa, self.actions);
    }
};

pub fn main(agent: *Agent) void {
    var buffer: [Agent.max_queued][]const u8 = undefined;
    var self: Scheduler = .{
        .agent = agent,
        .queued = .initBuffer(&buffer),
        .display = agent.activity_display,
        .root = .{ .session = &agent.root },
    };
    std.debug.assert(self.display.current() == null);
    defer self.children.deinit(agent.gpa);
    defer self.streaming.deinit(agent.gpa);
    defer if (self.option_functions) |options| agent.gpa.free(options);
    defer agent.gpa.free(self.shown_options);
    defer self.open_dialogs.deinit(agent.gpa);
    defer actions.freeList(agent.gpa, self.custom_actions);
    self.refreshCustomActions();
    self.publish();
    while (self.goesOn()) {
        const queues = .{ .requests = &agent.inbox, .events = &agent.events };
        const taken = agent.doorbell.select(agent.io, queues, self.nextDeadline()) catch |err| switch (err) {
            error.Canceled => unreachable,
        };
        const next = switch (taken) {
            .requests => |request| {
                self.handle(request);
                continue;
            },
            .timeout => {
                self.timersExpired();
                continue;
            },
            .events => |event| event,
        };
        switch (next) {
            .message => |message| {
                self.observe(message);
                self.send(message);
            },
            .attached => |attached| {
                defer attached.deinit(agent.gpa);
                self.working -= 1;
                self.finishAttach(attached);
            },
            .done => {
                self.working -= 1;
                self.clearCall();
                self.finish();
            },
            .run => |answered| {
                self.working -= 1;
                self.restore(answered.returned);
                self.workerAnswered(answered.returned.context, answered.event);
            },
            .calls_ended => |returned| {
                self.working -= 1;
                self.restore(returned);
                self.workerAnswered(returned.context, recordCalls(returned.context));
            },
            .spawn => |spawn| self.startChild(spawn),
            .end => {
                self.ending = true;
                self.stop();
            },
            .key_ended => {
                self.keys -= 1;
                self.publish();
            },
            .delivered => self.deliveries -= 1,
            .outbox => |report| self.outboxNews(report.seq, report.news),
            .painted => |done| self.finishPaint(done),
            .wake => |event| self.wake(event),
            .chosen => {
                const selected = self.selection();
                self.agent.wanted_level = selected.wanted;
                self.announce(selected);
                self.checkModelAgain();
            },
            .rebound => {
                self.sendBindings();
                self.refreshCustomActions();
                self.publish();
                self.repaint();
            },
            .activity => |text| {
                if (!self.running or text.len == 0) {
                    self.setActivityText(null);
                    agent.gpa.free(text);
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
                defer agent.gpa.free(name);
                _ = self.runNamedAction(name, "");
            },
            .sessions_listed => |listed| {
                self.working -= 1;
                switch (listed.result) {
                    .ok => |list| {
                        if (agent.session_id.len > 0) {
                            for (list) |*entry| {
                                if (std.mem.eql(u8, entry.id, agent.session_id)) entry.locked = false;
                            }
                        }
                        self.answer(listed.reply, .{ .list_sessions = list });
                    },
                    .err => |msg| {
                        defer agent.gpa.free(msg);
                        self.failMessage(listed.reply, .session_failed, msg);
                    },
                }
            },
            .dialog_open => |open| self.openDialog(open.dialog, open.handler),
            .dialog_close => |id| if (self.dialogIndex(id)) |index| {
                const before = self.blockedReason();
                _ = self.open_dialogs.orderedRemove(index);
                self.send(.{ .dialog_close = id });
                if (self.blockedReason() != before) self.sendStatus();
            },
        }
    }
    self.workers.await(agent.io) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
    std.debug.assert(self.children.items.len == 0);
    self.clearCall();
    for (self.pending_events.items) |event| event.deinit(agent.gpa);
    self.pending_events.deinit(agent.gpa);
    for (self.unseen.items) |notice| agent.gpa.free(notice.text);
    self.unseen.deinit(agent.gpa);
    if (self.returned) |text| agent.gpa.free(text);
    if (self.activity_text) |text| agent.gpa.free(text);
}

/// Whether the scheduler takes more events. Once the work that it waits for
/// ended, it closes the outboxes and takes events until their writers ended.
fn goesOn(self: *Scheduler) bool {
    if (!self.ending) return true;
    if (self.running or self.keys > 0 or self.deliveries > 0 or self.working > 0) return true;
    if (self.pending != null) self.dropAttach().close();
    if (self.ui) |outbox| {
        outbox.close();
        self.ui = null;
    }
    return self.writers > 0;
}

fn outboxNews(self: *Scheduler, seq: u32, news: Outbox.News) void {
    switch (news) {
        .stale => if (self.ui) |outbox| if (outbox.seq == seq) self.resync(),
        .gone => {
            if (self.restarting) |*restarting| if (restarting.seq == seq) {
                restarting.refused = true;
            };
            if (self.ui) |outbox| if (outbox.seq == seq) self.detachUi().close();
        },
        .ended => {
            self.writers -= 1;
            const restarting = self.restarting orelse return;
            if (restarting.seq != seq) return;
            self.restarting = null;
            if (!restarting.refused) self.restart();
        },
    }
}

/// Gives the attached UI the whole state again, after it missed messages.
fn resync(self: *Scheduler) void {
    self.ui.?.synced();
    self.budget = .exempt;
    defer self.budget = .limited;
    self.send(.resync);
    self.greet(true);
    self.sendBindings();
    self.sendSession();
    if (self.shown_options.len > 0) {
        if (self.agent.gpa.dupe(u8, self.shown_options)) |copy| {
            self.send(.{ .options = copy });
        } else |_| {}
    }
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
    self.announce(self.selection());
}

/// An outbox for `sink` whose writer runs, or null when no task is free.
fn openOutbox(self: *Scheduler, sink: UiSink, seq: u32) ?*Outbox {
    const agent = self.agent;
    const report = agent.outboxReport();
    const outbox = Outbox.create(agent.gpa, agent.io, sink, seq, agent.outbox_bytes, report) catch return null;
    self.workers.concurrent(agent.io, Outbox.write, .{outbox}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => {
            outbox.destroy();
            return null;
        },
    };
    self.writers += 1;
    return outbox;
}

/// Forgets the attached UI and returns its outbox, which the caller closes.
fn detachUi(self: *Scheduler) *Outbox {
    const outbox = self.ui.?;
    self.ui = null;
    self.refresh_at = null;
    self.cancelDialogs();
    return outbox;
}

/// Takes ownership of `text` and displays it instead of "Working".
fn setActivityText(self: *Scheduler, text: ?[]const u8) void {
    if (self.activity_text) |old| self.agent.gpa.free(old);
    self.activity_text = text;
    self.showActivity();
}

/// Updates displayed activity according to `ActivityDisplay` timing rules.
fn showActivity(self: *Scheduler) void {
    const agent = self.agent;
    const wanted: ?ui_status.Activity = switch (self.catalog) {
        .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
        .idle => if (self.compacting) .{
            .text = "Compacting",
        } else if (self.running) .{ .text = self.activity_text orelse "Working" } else null,
    };
    const now = std.Io.Clock.awake.now(agent.io).toMilliseconds();
    const outcome = self.display.update(now, wanted);
    if (outcome.changed) {
        if (self.blockedReason() == null) self.sendStatus();
        self.repaint();
    }
    self.tick_at = if (outcome.next_ms) |at| fromNow(agent.io, at - now) else null;
}

fn fromNow(io: std.Io, delay_ms: i64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromMilliseconds(delay_ms), .clock = .awake });
}

fn nextDeadline(self: *const Scheduler) ?std.Io.Clock.Timestamp {
    const tick = self.tick_at orelse return self.refresh_at;
    const refresh = self.refresh_at orelse return tick;
    return if (tick.raw.nanoseconds < refresh.raw.nanoseconds) tick else refresh;
}

fn timersExpired(self: *Scheduler) void {
    const now = std.Io.Clock.awake.now(self.agent.io).nanoseconds;
    if (self.tick_at) |at| if (at.raw.nanoseconds <= now) {
        self.tick_at = null;
        self.showActivity();
    };
    if (self.refresh_at) |at| if (at.raw.nanoseconds <= now) {
        self.refresh_at = null;
        self.repaint();
    };
}

fn blockedReason(self: *const Scheduler) ?protocol.core.Status.Reason {
    if (self.open_dialogs.items.len == 0) return null;
    const top = self.open_dialogs.items[self.open_dialogs.items.len - 1];
    return if (top.handler.deliver == Agent.confirmReply) .permission else .question;
}

/// Tells the UI the current core status.
fn sendStatus(self: *Scheduler) void {
    if (self.blockedReason()) |reason| return self.send(.{ .status = .{ .blocked = reason } });
    const shown = self.display.current() orelse return self.send(.{ .status = .idle });
    const text = self.agent.gpa.dupe(u8, shown.text) catch return;
    self.send(.{ .status = .{ .working = .{ .text = text, .progress = shown.progress } } });
}

/// Has the functions in the options of the UI evaluated again on a worker.
/// A paint that comes while one runs makes one more after it.
fn repaint(self: *Scheduler) void {
    if (self.painting) {
        self.paint_again = true;
        return;
    }
    if (self.ending) return;
    const outbox = self.ui orelse return;
    const options = self.option_functions orelse return;
    const agent = self.agent;
    const job = self.makePaintJob() catch return;
    job.seq = outbox.seq;
    job.options = job.arena.allocator().dupe(u8, options) catch {
        job.deinit(agent.gpa);
        return;
    };
    // Without a task, the options stay as they are.
    self.workers.concurrent(agent.io, Agent.paintWorker, .{ agent, job }) catch {
        job.deinit(agent.gpa);
        return;
    };
    self.working += 1;
    self.painting = true;
}

fn makePaintJob(self: *Scheduler) std.mem.Allocator.Error!*Agent.PaintJob {
    const agent = self.agent;
    const job = try agent.gpa.create(Agent.PaintJob);
    job.arena = .init(agent.gpa);
    errdefer job.deinit(agent.gpa);
    const arena = job.arena.allocator();
    const now = agent.chosen();
    const level: ?models.Level = if (now) |known| if (models.reasons(known.entry))
        known.selection.level
    else
        null else null;
    var status: ui_status.Status = .{
        .model = if (now) |known| try arena.dupe(u8, known.name) else "",
        .level = level,
        .cwd = try arena.dupe(u8, agent.cwd),
        .home = if (agent.home) |home| try arena.dupe(u8, home) else null,
        .now_ms = @intCast(@divTrunc(std.Io.Clock.real.now(agent.io).nanoseconds, std.time.ns_per_ms)),
    };
    try agent.fillUsage(arena, &status);
    status.actions = try agent.statusActions(arena);
    if (self.display.current()) |activity| {
        status.activity = .{
            .text = try arena.dupe(u8, activity.text),
            .progress = activity.progress,
        };
    }
    job.status = status;
    return job;
}

/// A worker evaluated the functions in the options of the UI.
fn finishPaint(self: *Scheduler, done: Agent.Painted) void {
    const gpa = self.agent.gpa;
    defer done.deinit(gpa);
    self.working -= 1;
    self.painting = false;
    self.refresh_at = null;
    if (self.paint_again) {
        self.paint_again = false;
        self.repaint();
        if (self.painting) return;
    }
    const outbox = self.ui orelse return;
    if (outbox.seq != done.seq) return;
    if (done.options) |options| if (!std.mem.eql(u8, options, self.shown_options)) {
        self.showOptions(options) catch return;
    };
    self.refreshAt(done.expires_ms);
}

/// Sends `options` to the UI, which has them from now on.
fn showOptions(self: *Scheduler, options: []const u8) std.mem.Allocator.Error!void {
    const gpa = self.agent.gpa;
    const kept = try gpa.dupe(u8, options);
    errdefer gpa.free(kept);
    const sent = try gpa.dupe(u8, options);
    gpa.free(self.shown_options);
    self.shown_options = kept;
    self.send(.{ .options = sent });
}

/// Paints again at `expires`, in ms since the epoch, or not before
/// `Agent.min_refresh_ms` from now.
fn refreshAt(self: *Scheduler, expires: ?i64) void {
    const io = self.agent.io;
    const at = expires orelse return;
    const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    const delay_ms = @max(at - now, Agent.min_refresh_ms);
    self.refresh_at = fromNow(io, delay_ms);
}

/// Tracks the active tool call from its messages so actions route
/// without locking.
fn observe(self: *Scheduler, message: protocol.core.Message) void {
    switch (message) {
        .tool_start => |start| {
            self.clearCall();
            const gpa = self.agent.gpa;
            const id = gpa.dupe(u8, start.call_id) catch return;
            const copy = actions.copyList(gpa, start.actions) catch return gpa.free(id);
            self.call = .{ .id = id, .actions = copy };
            self.publish();
        },
        .tool_result => |result| if (self.call) |call| {
            if (std.mem.eql(u8, call.id, result.call_id)) {
                self.clearCall();
                self.publish();
            }
        },
        .usage => self.repaint(),
        // Only the root session's reply sends deltas.
        .thinking_delta => |delta| self.streaming.thinking.appendSlice(self.agent.gpa, delta) catch return,
        .text_delta => |delta| self.streaming.text.appendSlice(self.agent.gpa, delta) catch return,
        .tool_call => |call| if (call.parent == null) {
            const gpa = self.agent.gpa;
            const copy: protocol.core.Message = .{ .tool_call = wire.own(@TypeOf(call), gpa, call) catch return };
            self.streaming.calls.append(gpa, copy) catch copy.deinit(gpa);
        },
        else => {},
    }
}

fn dialogIndex(self: *Scheduler, id: u32) ?usize {
    for (self.open_dialogs.items, 0..) |open, index| {
        if (open.id == id) return index;
    }
    return null;
}

/// Shows the dialog, which the scheduler owns, or tells its handler that it
/// was cancelled when no UI can show it.
fn openDialog(self: *Scheduler, dialog: dialogs.Dialog, handler: Agent.DialogHandler) void {
    const gpa = self.agent.gpa;
    show: {
        if (self.ui == null and self.pending == null) break :show;
        if (self.stopping) break :show;
        const before = self.blockedReason();
        self.open_dialogs.append(gpa, .{ .id = dialog.id, .handler = handler }) catch break :show;
        self.send(.{ .dialog_open = dialog });
        if (self.blockedReason() != before) self.sendStatus();
        return;
    }
    dialog.deinit(gpa);
    self.deliver(handler, .{ .id = dialog.id, .answer = .cancel });
}

/// Gives owned `dialog_reply` to `handler`. The scheduler ends only after each
/// handler that is not its own handled its reply.
fn deliver(self: *Scheduler, handler: Agent.DialogHandler, dialog_reply: dialogs.Reply) void {
    const agent = self.agent;
    defer dialog_reply.deinit(agent.gpa);
    if (Agent.native(handler)) {
        handler.deliver(handler.ctx, dialog_reply, .nobody) catch return self.sendNotice(.err, "out of memory");
        return;
    }
    handler.deliver(handler.ctx, dialog_reply, agent.endedDelivery()) catch
        return self.sendNotice(.err, "out of memory");
    self.deliveries += 1;
}

/// Cancels every open dialog, because no UI shows them.
fn cancelDialogs(self: *Scheduler) void {
    const before = self.blockedReason();
    for (self.open_dialogs.items) |open| self.deliver(open.handler, .{ .id = open.id, .answer = .cancel });
    self.open_dialogs.clearRetainingCapacity();
    if (before != null) self.sendStatus();
}

fn clearCall(self: *Scheduler) void {
    if (self.call) |call| call.deinit(self.agent.gpa);
    self.call = null;
}

fn refreshCustomActions(self: *Scheduler) void {
    const agent = self.agent;
    const caller = agent.caller orelse return;
    const list_fn = caller.list orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
    defer arena_state.deinit();
    const listed = list_fn(caller.ctx, arena_state.allocator()) catch return;
    if (actions.sameList(listed, self.custom_actions)) return;
    const copy = actions.copyList(agent.gpa, listed) catch return;
    actions.freeList(agent.gpa, self.custom_actions);
    self.custom_actions = copy;
}

/// Contextual core and tool actions that can run now: those of the running
/// call, then `recall` and `interrupt` or `compact`.
fn coreAvailable(self: *Scheduler, buffer: []actions.Available) []const actions.Available {
    var count: usize = 0;
    if (self.call) |call| for (call.actions) |action| {
        if (count == buffer.len - 2) break;
        buffer[count] = action;
        count += 1;
    };
    if (self.selection().isNone()) {
        if (self.keys > 0) {
            buffer[count] = actions.interrupt;
            count += 1;
        }
        return buffer[0..count];
    }
    if (self.queued.items.len > 0) {
        buffer[count] = actions.recall;
        count += 1;
    }
    buffer[count] = if (self.running or self.keys > 0) actions.interrupt else actions.compact;
    count += 1;
    return buffer[0..count];
}

/// Tells the agent, the UI and the footer which actions can run now, when
/// that changed.
fn publish(self: *Scheduler) void {
    const agent = self.agent;
    var buffer: [16]actions.Available = undefined;
    const core = self.coreAvailable(&buffer);
    const custom = self.custom_actions;
    const core_same = agent.core_actions == core.len and
        actions.sameList(core, agent.available[0..agent.core_actions]);
    const custom_same = actions.sameList(custom, agent.available[agent.core_actions..]);
    if (core_same and custom_same) return;

    const copy = actions.copyConcat(agent.gpa, core, custom) catch return;
    {
        agent.status_lock.lockUncancelable(agent.io);
        defer agent.status_lock.unlock(agent.io);
        actions.freeList(agent.gpa, agent.available);
        agent.available = copy;
        agent.core_actions = core.len;
    }
    self.sendActions();
    if (!core_same) self.repaint();
}

fn sendActions(self: *Scheduler) void {
    const copy = actions.copyList(self.agent.gpa, self.agent.available) catch return;
    self.send(.{ .actions = copy });
}

fn sendBindings(self: *Scheduler) void {
    if (self.bindingsMessage()) |message| self.send(message);
}

/// The key bindings for the UI, or null when memory runs out.
fn bindingsMessage(self: *Scheduler) ?protocol.core.Message {
    const gpa = self.agent.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = self.agent.bindings.snapshot(arena) catch return null;
    const list = gpa.alloc(protocol.core.Binding, all.len) catch return null;
    var made: usize = 0;
    for (all, list) |binding, *out| {
        const key = actions.spell(gpa, binding.key) catch break;
        const name = gpa.dupe(u8, switch (binding.action) {
            .name => |name| name,
            .function => "",
        }) catch {
            gpa.free(key);
            break;
        };
        // A function's arguments stay with the core, which runs it.
        const args: []const u8 = if (binding.action == .function) "" else gpa.dupe(u8, binding.args_json) catch {
            gpa.free(key);
            gpa.free(name);
            break;
        };
        out.* = .{ .id = binding.id, .key = key, .action = name, .args = args };
        made += 1;
    }
    if (made < list.len) {
        (protocol.core.Message{ .bindings = list[0..made] }).deinit(gpa);
        return null;
    }
    return .{ .bindings = list };
}

/// Runs the action `name` of the core with the arguments `args_json`,
/// which may be empty. Returns false when it cannot run now.
fn runAction(self: *Scheduler, name: []const u8, args_json: []const u8) bool {
    const agent = self.agent;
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
    const call = self.call orelse return false;
    for (call.actions, 0..) |action, index| {
        if (!std.mem.eql(u8, action.name, name)) continue;
        const put = agent.actions.putUncancelable(agent.io, &.{@intCast(index)}, 0) catch 0;
        return put == 1;
    }
    return false;
}

/// Ends the run and stops the functions of keys. False when neither runs.
fn interrupt(self: *Scheduler) bool {
    const agent = self.agent;
    if (!self.running and self.keys == 0) return false;
    if (self.keys > 0) if (agent.caller) |caller| caller.stop(caller.ctx);
    if (self.running) {
        agent.abort.set(agent.io);
        self.interruptRun();
    }
    return true;
}

const ActionRun = enum { ran, unknown, busy };

fn runNamedAction(self: *Scheduler, name: []const u8, args_json: []const u8) ActionRun {
    if (self.runAction(name, args_json)) return .ran;
    const agent = self.agent;
    const caller = agent.caller orelse return .unknown;
    const lookup = caller.lookup orelse return .unknown;
    const function = lookup(caller.ctx, name) orelse return .unknown;
    caller.call(caller.ctx, function, args_json, agent.endedKey()) catch return .busy;
    self.keys += 1;
    self.publish();
    return .ran;
}

/// Executes the action bound to `binding_id`.
fn press(self: *Scheduler, reply: Reply, binding_id: u32) void {
    const agent = self.agent;
    var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
    defer arena_state.deinit();
    const binding = (agent.bindings.get(arena_state.allocator(), binding_id) catch null) orelse
        return self.fail(reply, .unknown_action);
    switch (binding.action) {
        .function => |function| {
            const caller = agent.caller orelse return self.fail(reply, .unknown_action);
            caller.call(caller.ctx, function, binding.args_json, agent.endedKey()) catch {
                return self.fail(reply, .busy);
            };
            self.keys += 1;
            self.publish();
            self.answer(reply, .press);
        },
        .name => |name| switch (self.runNamedAction(name, binding.args_json)) {
            .ran => self.answer(reply, .press),
            .busy => self.fail(reply, .busy),
            .unknown => self.fail(reply, .unknown_action),
        },
    }
}

fn handle(self: *Scheduler, request: Request) void {
    const reply: Reply = .{ .id = request.id, .to = request.from };
    switch (request.method) {
        .press, .run_action, .dialog_reply => if (!self.isAttached(request.from)) {
            request.deinit(self.agent.gpa);
            return self.fail(reply, .not_attached);
        },
        .restart, .stop => if (!self.isPrimary(request.from)) {
            return self.fail(reply, if (self.isPending(request.from)) .busy else .not_primary);
        },
        else => {},
    }
    switch (request.method) {
        .attach => |ui| self.attach(reply, ui),
        .restart => {
            if (self.busy()) return self.fail(reply, .busy);
            if (self.agent.restart == null) return self.fail(reply, .restart_failed);
            // The UI attaches again, to the new core or to this one when
            // the restart fails. The restart runs once the UI has the
            // response.
            self.answer(reply, .restart);
            const outbox = self.detachUi();
            self.restarting = .{ .seq = outbox.seq };
            outbox.close();
        },
        .detach => self.detach(reply),
        .stop => {
            self.answer(reply, .stop);
            self.ui.?.close();
            self.ui = null;
            self.stop();
        },
        .press => |binding| self.press(reply, binding),
        .run_action => |action| {
            defer self.agent.gpa.free(action.name);
            defer self.agent.gpa.free(action.args_json);
            switch (self.runNamedAction(action.name, action.args_json)) {
                .ran => self.answer(reply, .run_action),
                .busy => self.fail(reply, .busy),
                .unknown => self.fail(reply, .unknown_action),
            }
        },
        .dialog_reply => |dialog_reply| {
            const index = self.dialogIndex(dialog_reply.id) orelse {
                dialog_reply.deinit(self.agent.gpa);
                return self.fail(reply, .unknown_action);
            };
            const before = self.blockedReason();
            const handler = self.open_dialogs.orderedRemove(index).handler;
            self.answer(reply, .dialog_reply);
            if (self.blockedReason() != before) self.sendStatus();
            self.deliver(handler, dialog_reply);
        },
        .list_sessions => |params| self.listSessions(reply, params.all),
        .new_session => self.newSession(reply),
        .switch_session => |target| self.switchSession(reply, target.id, target.cwd),
        // Only the shims ask, on the socket of the core.
        .sandbox_run => {
            request.deinit(self.agent.gpa);
            self.fail(reply, .unsupported);
        },
        .submit => |prompt| self.submit(reply, prompt),
        .interrupt => {
            self.answer(reply, .interrupt);
            _ = self.interrupt();
        },
        .set_model => |name| {
            defer self.agent.gpa.free(name);
            const index = models.indexOf(self.agent.models, name) orelse return self.fail(reply, .unknown_model);
            if (!self.selectable(index)) {
                return self.fail(reply, .unknown_model);
            }
            self.selectModel(reply, .set_model, index);
        },
        .set_thinking => |level| {
            const current = self.selection();
            if (current.isNone()) return self.fail(reply, .no_model);
            self.agent.wanted_level = level;
            const entry = &self.agent.models[current.model];
            self.select(
                reply,
                .set_thinking,
                .{ .model = current.model, .level = models.clamp(entry, level), .wanted = level },
            );
        },
    }
}

/// Whether `ui` is the attached UI, or the UI whose attach is not done.
fn isAttached(self: *Scheduler, ui: UiSink) bool {
    return self.isPrimary(ui) or self.isPending(ui);
}

/// Whether `ui` is the UI whose attach is in progress.
fn isPending(self: *Scheduler, ui: UiSink) bool {
    return if (self.pending) |pending| pending.outbox.sink.eql(ui) else false;
}

/// Whether `ui` is the primary UI of the session.
fn isPrimary(self: *Scheduler, ui: UiSink) bool {
    return if (self.ui) |attached| attached.sink.eql(ui) else false;
}

/// Whether a prompt runs or waits, or a job runs. A new core cannot go on
/// with them.
fn busy(self: *Scheduler) bool {
    const jobs_run = if (self.agent.jobs) |jobs| jobs.running() > 0 else false;
    return self.running or self.queued.items.len > 0 or jobs_run;
}

/// Replaces the core, or tells why it cannot.
fn restart(self: *Scheduler) void {
    var buffer: [128]u8 = undefined;
    if (self.busy()) return self.sendNotice(.err, "cannot restart: busy");
    const replace = self.agent.restart.?;
    const current = self.selection();
    const model = if (current.isNone()) null else self.agent.full_names[current.model];
    const err = replace.run(replace.ctx, self.agent.session_id, model, current.wanted);
    self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
}

fn selection(self: *Scheduler) Agent.Selection {
    return .unpack(self.agent.selection.load(.acquire));
}

fn selectable(self: *Scheduler, index: usize) bool {
    return self.agent.usable(&self.agent.models[index]);
}

/// Takes the place of the models with `entries`, as `Agent.replaceModels` says.
fn replaceModels(
    self: *Scheduler,
    entries: []const models.Entry,
    full_names: []const []const u8,
    fallback: []const u8,
) void {
    const agent = self.agent;
    if (entries.len > std.math.maxInt(u16)) return self.sendNotice(.err, "the new list has too many models");
    const old_name, const kept, const selected = swap: {
        agent.status_lock.lockUncancelable(agent.io);
        defer agent.status_lock.unlock(agent.io);
        const now = self.selection();
        const old_name = if (now.isNone()) "" else agent.full_names[now.model];
        // A model whose catalog has not come yet keeps waiting.
        const kept = for (full_names, entries, 0..) |name, *entry, at| {
            if (std.mem.eql(u8, name, old_name)) break if (agent.providerOf(entry) != null) at else null;
        } else null;
        const given = if (models.indexOf(
            entries,
            fallback,
        )) |at| if (agent.usable(&entries[at])) at else null else null;
        const index = kept orelse given orelse for (entries, 0..) |*entry, at| {
            if (agent.usable(entry)) break at;
        } else break :swap .{ old_name, kept, null };
        const selected: Agent.Selection = .{
            .model = @intCast(index),
            .level = models.clamp(&entries[index], now.wanted),
            .wanted = now.wanted,
        };
        agent.models = entries;
        agent.full_names = full_names;
        agent.selection.store(selected.pack(), .release);
        break :swap .{ old_name, kept, selected };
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
    self.announce(now);
    self.publish();
}

/// Selects a model, at the level nearest to the one the user asked for.
fn selectModel(self: *Scheduler, reply: Reply, method: std.meta.Tag(Request.Method), index: usize) void {
    self.select(reply, method, .{
        .model = @intCast(index),
        .level = models.clamp(&self.agent.models[index], self.agent.wanted_level),
        .wanted = self.agent.wanted_level,
    });
}

/// Makes `selected` the selection of the next request, tells the UI and
/// then answers the request that asked for it.
fn select(self: *Scheduler, reply: Reply, method: std.meta.Tag(Request.Method), selected: Agent.Selection) void {
    self.agent.selection.store(selected.pack(), .release);
    defer self.answer(reply, .done(method));
    self.announce(selected);
}

fn announce(self: *Scheduler, selected: Agent.Selection) void {
    self.repaint();
    if (selected.isNone()) return;
    const entry = &self.agent.models[selected.model];
    const model = self.agent.gpa.dupe(u8, self.agent.full_names[selected.model]) catch return;
    self.send(.{ .selection = .{ .model = model, .level = if (models.reasons(entry)) selected.level else null } });
}

/// Replays session history, queued prompts, and active run state to the UI.
fn replay(self: *Scheduler) void {
    self.send(.replay_start);
    defer self.send(.replay_end);
    self.replayFile() catch |err| {
        var text: [128]u8 = undefined;
        self.sendNotice(
            .err,
            std.mem.print(&text, "cannot show the earlier conversation: {t}", .{err}) catch unreachable,
        );
    };
    const gpa = self.agent.gpa;
    for (self.pending_events.items) |event| {
        const copy = wire.own(
            @FieldType(protocol.core.Message, "event"),
            gpa,
            .{ .source = event.source, .text = event.text },
        ) catch continue;
        self.send(.{ .event = copy });
    }
    for (self.queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
    if (self.running) self.send(.agent_start);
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
}

fn replayFile(self: *Scheduler) !void {
    const span = trace.begin("session.replay");
    defer span.end();
    const agent = self.agent;
    const gpa = agent.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = (try agent.readEarlier(arena)) orelse return;
    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path) |record| switch (record) {
        .user => |user| self.send(.{ .user_message = try gpa.dupe(u8, user.text) }),
        .assistant => |assistant| {
            if (assistant.thinking.len > 0) self.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) self.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |call| {
                const raw: sessions.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => {
                        try hidden.append(arena, call.id);
                        continue;
                    },
                };
                self.send(.{ .tool_call = try wire.own(@FieldType(protocol.core.Message, "tool_call"), gpa, .{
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
            } else self.send(.{ .tool_result = try wire.own(@FieldType(protocol.core.Message, "tool_result"), gpa, .{
                .call_id = result.call_id,
                .is_error = result.is_error,
                .summary = result.summary,
                .expanded = result.expanded,
            }) });
        },
        .event => |event| self.send(
            .{
                .event = try wire.own(
                    @FieldType(protocol.core.Message, "event"),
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
fn attach(self: *Scheduler, reply: Reply, request: @FieldType(Request.Method, "attach")) void {
    const agent = self.agent;
    const gpa = agent.gpa;
    const id = reply.id;
    const ui = reply.to;
    const refused: ?protocol.core.Response.Error.Code = if (request.version != protocol.version)
        .incompatible
    else if (self.ui != null or self.pending != null)
        .already_attached
    else
        null;
    if (refused) |code| {
        (Request{ .id = id, .from = ui, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, code);
    }
    self.attach_seq +%= 1;
    const seq = self.attach_seq;
    const outbox = self.openOutbox(ui, seq) orelse {
        (Request{ .id = id, .from = ui, .method = .{ .attach = request } }).deinit(gpa);
        return self.fail(reply, .busy);
    };
    self.pending = .{ .id = id, .outbox = outbox, .session = self.describeSession() };
    {
        self.budget = .exempt;
        defer self.budget = .limited;
        self.greet(request.replay);
    }
    if (request.options.len > 0 or request.actions.len > 0) hooks: {
        const paint = self.makePaintJob() catch break :hooks;
        const hooks: Agent.Attach = .{
            .seq = seq,
            .name = request.name,
            .options = request.options,
            .actions = request.actions,
            .paint = paint,
        };
        if (self.workers.concurrent(agent.io, Agent.attachWorker, .{ agent, hooks })) {
            self.working += 1;
            return;
        } else |err| switch (err) {
            // Without a task, the UI attaches without the hooks.
            error.ConcurrencyUnavailable => paint.deinit(gpa),
        }
    }
    defer (Request{ .id = id, .from = ui, .method = .{ .attach = request } }).deinit(gpa);
    self.finishAttach(.{
        .seq = seq,
        .arena = null,
        .name = request.name,
        .options = request.options,
        .actions = request.actions,
    });
}

/// Sends the core's state to a UI on attach or resync.
fn greet(self: *Scheduler, with_replay: bool) void {
    self.sendStatus();
    if (with_replay) self.replay();
    // After the replay, so that replay_start does not clear it.
    if (self.agent.usageReport()) |report| self.send(.{ .usage = report });
    if (self.returned) |text| {
        self.returned = null;
        self.send(.{ .prompts_returned = .{ .count = 0, .text = text } });
    }
    for (self.agent.notices) |notice| self.sendNotice(notice.kind, notice.text);
    for (self.unseen.items) |notice| self.send(.{ .notice = notice });
    self.unseen.clearRetainingCapacity();
    self.sendActions();
}

/// Registers the default keys of the actions of the UI, replies to its
/// attach with its options and the bindings, then attaches it. No-op if it
/// is no longer pending.
fn finishAttach(self: *Scheduler, attached: Agent.Attached) void {
    const gpa = self.agent.gpa;
    const pending = self.pending orelse return;
    if (pending.outbox.seq != attached.seq) return;
    self.pending = null;
    self.agent.bindings.bindUi(attached.name, attached.actions) catch |err| switch (err) {
        // The UI attaches without the default keys of its actions.
        error.OutOfMemory => {},
    };
    var session_reply = pending.session;
    session_reply.options = gpa.dupe(u8, attached.options) catch "";
    self.keepOptions(attached);
    if (self.bindingsMessage()) |bindings| pending.outbox.putFirst(bindings);
    const outcome: protocol.core.Response.Outcome = .{ .result = .{ .attach = session_reply } };
    pending.outbox.putFirst(.{ .response = .{ .id = pending.id, .outcome = outcome } });
    pending.outbox.release();
    self.ui = pending.outbox;
    self.budget = .exempt;
    defer self.budget = .limited;
    // After the replay, so that replay_start does not clear them.
    for (attached.notes) |note| self.sendNotice(note.kind, note.text);
}

/// Keeps the options of a UI that attaches, to evaluate their functions
/// again when the state changes.
fn keepOptions(self: *Scheduler, attached: Agent.Attached) void {
    const gpa = self.agent.gpa;
    if (self.option_functions) |old| gpa.free(old);
    self.option_functions = null;
    gpa.free(self.shown_options);
    self.shown_options = "";
    self.refresh_at = null;
    const functions = attached.functions orelse return;
    self.shown_options = gpa.dupe(u8, attached.options) catch return;
    self.option_functions = gpa.dupe(u8, functions) catch return;
    self.refreshAt(attached.expires_ms);
}

/// Fails the pending attach and returns its outbox, which the caller
/// closes. Its UI still gets the responses queued for it. The notices and
/// returned prompts wait for the next UI.
fn dropAttach(self: *Scheduler) *Outbox {
    const gpa = self.agent.gpa;
    const pending = self.pending.?;
    self.pending = null;
    pending.session.deinit(gpa);
    const outbox = pending.outbox;
    const held = outbox.takeHeld(gpa) catch &.{};
    defer gpa.free(held);
    outbox.putFirst(.{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .detached } } } });
    outbox.release();
    for (held) |message| switch (message) {
        .response => outbox.put(message, .exempt),
        // The next UI gets the startup notices when it attaches.
        .notice => |notice| if (self.startedWith(notice)) message.deinit(gpa) else self.send(message),
        else => self.send(message),
    };
    self.cancelDialogs();
    return outbox;
}

fn startedWith(self: *const Scheduler, notice: Notice) bool {
    for (self.agent.notices) |startup| {
        if (startup.kind == notice.kind and std.mem.eql(u8, startup.text, notice.text)) return true;
    }
    return false;
}

/// A copy of the session for a UI. Empty when memory runs out, because
/// the attach must still get its answer.
fn describeSession(self: *Scheduler) protocol.core.Session {
    const gpa = self.agent.gpa;
    const selected = self.selection();
    const entry: ?*const models.Entry = if (selected.isNone()) null else &self.agent.models[selected.model];
    const name = if (selected.isNone()) "" else self.agent.full_names[selected.model];
    const model = gpa.dupe(u8, name) catch return .{ .model = "", .cwd = "" };
    const cwd = gpa.dupe(u8, self.agent.cwd) catch {
        gpa.free(model);
        return .{ .model = "", .cwd = "" };
    };
    const id = gpa.dupe(u8, self.agent.session_id) catch "";
    const home: ?[]const u8 = if (self.agent.home) |home| gpa.dupe(u8, home) catch null else null;
    return .{
        .id = id,
        .pid = self.agent.pid,
        .model = model,
        .level = if (entry) |known| if (models.reasons(known)) selected.level else null else null,
        .cwd = cwd,
        .home = home,
        .models = self.choices() catch &.{},
    };
}

/// The models that can be selected, with their levels, in `gpa`.
fn choices(self: *Scheduler) std.mem.Allocator.Error![]const protocol.core.Session.Choice {
    const gpa = self.agent.gpa;
    var list: std.ArrayList(protocol.core.Session.Choice) = .empty;
    errdefer {
        for (list.items) |choice| {
            gpa.free(choice.name);
            gpa.free(choice.levels);
        }
        list.deinit(gpa);
    }
    for (self.agent.models, 0..) |*entry, index| {
        if (!self.selectable(index)) continue;
        var levels: std.ArrayList(models.Level) = .empty;
        defer levels.deinit(gpa);
        if (models.reasons(entry)) {
            for (std.enums.values(models.Level)) |level| {
                if (entry.levels.get(level) != null) try levels.append(gpa, level);
            }
        }
        const name = try gpa.dupe(u8, self.agent.full_names[index]);
        errdefer gpa.free(name);
        try list.append(gpa, .{ .name = name, .levels = try levels.toOwnedSlice(gpa), .cost = entry.cost });
    }
    return list.toOwnedSlice(gpa);
}

fn detach(self: *Scheduler, reply: Reply) void {
    const response: protocol.core.Message = .{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } };
    const outbox = if (self.isPending(reply.to))
        self.dropAttach()
    else if (self.isPrimary(reply.to))
        self.detachUi()
    else {
        _ = reply.to.send(response);
        return;
    };
    outbox.put(response, .exempt);
    outbox.close();
}

/// Displays an event to the user and delivers it to the model per `raise`.
fn wake(self: *Scheduler, event: provider.Event) void {
    const gpa = self.agent.gpa;
    if (event.dupe(gpa)) |shown| {
        self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
    } else |_| {}
    if (self.stopping) return event.deinit(gpa);
    self.pending_events.append(gpa, event) catch return event.deinit(gpa);
    if (!self.running and !self.waiting_for_user and !self.selection().isNone()) {
        self.send(.agent_start);
        self.startRun(.{});
    }
}

fn startRun(self: *Scheduler, prompts: Agent.Prompts) void {
    std.debug.assert(!self.running);
    std.debug.assert(self.root.run == null);
    const agent = self.agent;
    const gpa = agent.gpa;
    self.setActivityText(null);
    agent.abort.reset();
    self.waited = blk: {
        const now = self.selection();
        if (now.isNone() or !agent.models[now.model].pending) {
            break :blk null;
        }

        break :blk gpa.dupe(u8, agent.full_names[now.model]) catch null;
    };
    self.root.session.?.run_context = .{ .waited = self.waited, .prompt_arena = .init(gpa) };
    self.root.run = .{ .max_retries = self.agent.retry.max_retries };
    self.running = true;
    self.publish();
    self.showActivity();
    self.root.session.?.out = self.ownSink();
    self.addInput(prompts) catch {
        self.endRun(&self.root, .out_of_memory);
        return;
    };
    _ = self.advance(&self.root, null);
}

/// Takes ownership of `self.held` and `prompts`.
fn addInput(self: *Scheduler, prompts: Agent.Prompts) !void {
    self.addEvents() catch |err| {
        for (prompts.items()) |prompt| self.agent.gpa.free(prompt);
        return err;
    };
    try self.root.session.?.addPrompts(prompts.items());
}

/// Adds events to the root session's history.
fn addEvents(self: *Scheduler) !void {
    const gpa = self.agent.gpa;
    defer self.pending_events.clearRetainingCapacity();
    for (self.pending_events.items, 0..) |event, index| {
        self.root.session.?.addEvent(event) catch |err| {
            for (self.pending_events.items[index + 1 ..]) |rest| rest.deinit(gpa);
            return err;
        };
    }
}

/// Drives a subagent's run until it ends, then wakes `spawn`.
fn startChild(self: *Scheduler, spawn: *Agent.Spawn) void {
    if (self.agent.abort.isSet()) return endSpawn(spawn, .done);
    const gpa = self.agent.gpa;
    self.children.ensureUnusedCapacity(gpa, 1) catch return endSpawn(spawn, .out_of_memory);
    const child = gpa.create(SessionContext) catch return endSpawn(spawn, .out_of_memory);
    child.* = .{
        .session = spawn.session,
        .run = .{ .max_retries = self.agent.retry.max_retries },
        .spawn = spawn,
    };
    child.session.?.run_context = .{ .waited = null, .prompt_arena = .init(gpa) };
    self.children.appendAssumeCapacity(child);
    child.session.?.out = self.ownSink();
    _ = self.advance(child, null);
}

fn endSpawn(spawn: *Agent.Spawn, outcome: Run.Outcome) void {
    const io = spawn.session.agent.io;
    spawn.outcome = outcome;
    spawn.ended.set(io);
}

const Step = union(enum) {
    next: Run.Event,
    ended,
};

/// Advances `context` through `initial` (or `begin` when null). Returns false
/// if the run ended (and `context` was freed for a subagent).
fn advance(self: *Scheduler, context: *SessionContext, initial: ?Run.Event) bool {
    var buffer: [Run.max_commands]Run.Command = undefined;
    var out: Run.Commands = .initBuffer(&buffer);
    if (initial) |event| context.run.?.handle(event, &out) else context.run.?.begin(&out);
    while (self.execute(context, out.items)) |step| {
        switch (step) {
            .next => |event| {
                out.clearRetainingCapacity();
                context.run.?.handle(event, &out);
            },
            .ended => return false,
        }
    }
    return true;
}

fn execute(self: *Scheduler, context: *SessionContext, commands: []const Run.Command) ?Step {
    for (commands) |command| switch (command) {
        .compact, .wait_tools, .prepare, .stream, .wait_retry => {
            if (self.runCommand(context, command)) |event| return .{ .next = event };
            return null;
        },
        .call => |index| {
            if (self.startCalls(context, index)) |event| return .{ .next = event };
            return null;
        },
        .add_prompts => {
            // After an interrupt, queued prompts return to the user instead of steering.
            if (context == &self.root and !self.agent.abort.isSet()) {
                context.session.?.addPrompts(self.takeQueued().items()) catch return .{ .next = .out_of_memory };
            }
        },
        .add_events => if (context == &self.root) {
            self.addEvents() catch return .{ .next = .out_of_memory };
        },
        .end => |outcome| {
            self.endRun(context, outcome);
            return .ended;
        },
        else => if (context.session.?.execute(command) catch return .{ .next = .out_of_memory }) |event| {
            return .{ .next = event };
        },
    };
    return null;
}

fn runCommand(self: *Scheduler, context: *SessionContext, command: Run.Command) ?Run.Event {
    const io = self.agent.io;
    const session = handOff(context);
    self.workers.concurrent(io, worker, .{ context, session, command }) catch {
        self.restore(.{ .context = context, .session = session });
        session.notify(.err, "no task is free to run the request");
        return .out_of_memory;
    };
    self.working += 1;
    return null;
}

/// Moves `context`'s session to a worker. The scheduler cannot reach it until
/// `restore` puts it back.
fn handOff(context: *SessionContext) *Session {
    const session = context.session.?;
    context.session = null;
    // The worker sends through the agent's sink. The scheduler's sink is for the scheduler's task.
    session.out = null;
    return session;
}

fn restore(self: *Scheduler, returned: Returned) void {
    std.debug.assert(returned.context.session == null);
    returned.session.out = self.ownSink();
    returned.context.session = returned.session;
}

fn worker(context: *SessionContext, session: *Session, command: Run.Command) void {
    const agent = session.agent;
    const event: Run.Event = if (session.execute(command)) |answered|
        answered.?
    else |err| switch (err) {
        error.OutOfMemory => .out_of_memory,
    };
    const answered: Answer = .{ .returned = .{ .context = context, .session = session }, .event = event };
    agent.events.putUncancelable(agent.io, .{ .run = answered }) catch unreachable;
}

fn workBatch(context: *SessionContext, session: *Session) void {
    const agent = session.agent;
    session.runBatch(&session.batch.?);
    const returned: Returned = .{ .context = context, .session = session };
    agent.events.putUncancelable(agent.io, .{ .calls_ended = returned }) catch unreachable;
}

fn workEnd(agent: *Agent) void {
    agent.registry.runEnd(agent.notifier());
    agent.events.putUncancelable(agent.io, .done) catch unreachable;
}

/// Gives each run an interrupt. While a worker holds a session, its run gets
/// the interrupt with the worker's answer. The abort makes the worker end early.
fn interruptRun(self: *Scheduler) void {
    self.interruptOne(&self.root);
    var index = self.children.items.len;
    while (index > 0) {
        index -= 1;
        self.interruptOne(self.children.items[index]);
    }
}

fn interruptOne(self: *Scheduler, context: *SessionContext) void {
    if (context.run == null or context.session == null) return;
    _ = self.advance(context, .interrupt);
}

fn startCalls(self: *Scheduler, context: *SessionContext, index: u32) ?Run.Event {
    const agent = self.agent;
    const session = context.session.?;
    std.debug.assert(session.batch == null);
    std.debug.assert(index < session.run_context.?.stream.?.kept_calls.len);
    std.debug.assert(!agent.abort.isSet());
    session.batch = Session.Batch.init(session, index) catch return .out_of_memory;
    const batch = &session.batch.?;
    if (session.parent == null) {
        // An action that came after the last call ended is not for this one. Drop it
        // before tool_start publishes this call's actions, so no new action is dropped.
        var stale: [4]u8 = undefined;
        _ = agent.actions.getUncancelable(agent.io, &stale, 0) catch 0;
    }
    for (batch.calls) |call| {
        // ziglint-ignore: Z026
        session.sendStart(batch.stream, call) catch {};
    }
    _ = handOff(context);
    self.workers.concurrent(agent.io, workBatch, .{ context, session }) catch {
        const text = "not run: no task is free to run the call";
        for (batch.results) |*outcome| outcome.result = tools.plainResult(outcome.arena.allocator(), text, true);
        self.restore(.{ .context = context, .session = session });
        return recordCalls(context);
    };
    self.working += 1;
    return null;
}

fn recordCalls(context: *SessionContext) Run.Event {
    const session = context.session.?;
    var batch = session.batch.?;
    session.batch = null;
    defer batch.deinit();
    session.recordBatch(&batch) catch return .out_of_memory;
    return .{ .called = @intCast(batch.calls.len) };
}

fn workerAnswered(self: *Scheduler, context: *SessionContext, event: Run.Event) void {
    // The reply goes to the session file in this step, or is dropped.
    if (context == &self.root and event == .streamed) self.streaming.clear(self.agent.gpa);
    if (context.run == null) return self.compacted(event);
    if (self.agent.abort.isSet() and !context.run.?.interrupted and event != .out_of_memory) {
        if (!self.advance(context, .interrupt)) return;
    }
    var next = event;
    if (context == &self.root and next == .streamed and next.streamed == .finished) {
        next.streamed.finished.events_pending = self.pending_events.items.len > 0;
    }
    _ = self.advance(context, next);
}

/// Ends a manual compaction.
fn compacted(self: *Scheduler, event: Run.Event) void {
    const root = &self.root;
    if (event == .out_of_memory) return self.endRun(root, .out_of_memory);
    _ = root.session.?.execute(.record_summary) catch return self.endRun(root, .out_of_memory);
    if (self.agent.abort.isSet()) self.sendNotice(.interrupted, "interrupted");
    self.endRun(root, .done);
}

fn checkModelAgain(self: *Scheduler) void {
    self.checkModel(&self.root);
    var index = self.children.items.len;
    while (index > 0) {
        index -= 1;
        self.checkModel(self.children.items[index]);
    }
}

fn checkModel(self: *Scheduler, context: *SessionContext) void {
    const run = context.run orelse return;
    if (run.state != .waiting_model) return;
    _ = self.advance(context, .{ .model = context.session.?.checkModel() });
}

fn endRun(self: *Scheduler, context: *SessionContext, outcome: Run.Outcome) void {
    const agent = self.agent;
    context.run = null;
    context.session.?.release();
    context.session.?.out = null;
    if (context.spawn) |spawn| {
        for (self.children.items, 0..) |child, index| {
            if (child == context) {
                _ = self.children.swapRemove(index);
                break;
            }
        } else unreachable;
        agent.gpa.destroy(context);
        return endSpawn(spawn, outcome);
    }
    if (outcome == .out_of_memory) self.sendNotice(.err, "out of memory");
    self.streaming.clear(agent.gpa);
    if (self.waited) |name| agent.gpa.free(name);
    self.waited = null;
    self.workers.concurrent(agent.io, workEnd, .{agent}) catch return self.finish();
    self.working += 1;
}

fn ownSink(self: *Scheduler) UiSink {
    return .{ .ctx = self, .sendFn = sendOwn };
}

fn sendOwn(ctx: *anyopaque, message: protocol.core.Message) bool {
    const self: *Scheduler = @ptrCast(@alignCast(ctx));
    self.observe(message);
    self.send(message);
    return true;
}

fn startCompact(self: *Scheduler, args_json: []const u8) bool {
    std.debug.assert(!self.running);
    std.debug.assert(self.root.session.?.run_context == null);
    const agent = self.agent;
    const Args = struct { instructions: []const u8 = "" };
    var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
    defer arena_state.deinit();
    const args: Args = if (args_json.len == 0) .{} else std.json.parseFromSliceLeaky(
        Args,
        arena_state.allocator(),
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch .{};
    const instructions = agent.gpa.dupe(u8, args.instructions) catch return false;
    agent.abort.reset();
    self.root.session.?.run_context = .{
        .waited = null,
        .now = self.root.session.?.chosen(),
        .prompt_arena = .init(agent.gpa),
        .instructions = instructions,
    };
    self.send(.agent_start);
    self.running = true;
    self.publish();
    self.showActivity();
    if (self.runCommand(&self.root, .{ .compact = .manual })) |event| self.compacted(event);
    return true;
}

fn submit(self: *Scheduler, reply: Reply, prompt: []const u8) void {
    if (self.stopping) {
        self.agent.gpa.free(prompt);
        return self.fail(reply, .refused);
    }
    if (self.selection().isNone()) {
        self.agent.gpa.free(prompt);
        return self.fail(reply, .no_model);
    }
    self.waiting_for_user = false;
    self.queued.appendBounded(prompt) catch {
        self.agent.gpa.free(prompt);
        return self.fail(reply, .refused);
    };
    if (self.running) self.publish();
    self.answer(reply, .submit);
    if (!self.running) {
        self.send(.agent_start);
        self.startRun(self.takeQueued());
    }
}

/// Drains all queued prompts and emits `prompt_start` for each.
fn takeQueued(self: *Scheduler) Agent.Prompts {
    var taken: Agent.Prompts = .{ .len = self.queued.items.len };
    @memcpy(taken.buffer[0..taken.len], self.queued.items);
    self.queued.clearRetainingCapacity();
    for (taken.items()) |_| self.send(.prompt_start);
    self.publish();
    return taken;
}

fn finish(self: *Scheduler) void {
    self.running = false;
    self.setActivityText(null);
    defer self.showActivity();
    defer self.publish();
    if (self.agent.abort.isSet()) {
        self.returnQueued();
        self.waiting_for_user = true;
    }
    if (self.queued.items.len > 0) {
        return self.startRun(self.takeQueued());
    }
    if (self.pending_events.items.len > 0 and !self.waiting_for_user and !self.stopping) {
        return self.startRun(.{});
    }
    self.send(.agent_end);
}

/// Ends the run and stops running key functions. The scheduler keeps running
/// until its workers are done, because they can still send to it.
fn stop(self: *Scheduler) void {
    const agent = self.agent;
    self.stopping = true;
    for (self.queued.items) |prompt| agent.gpa.free(prompt);
    self.queued.clearRetainingCapacity();
    self.cancelDialogs();
    agent.abort.set(agent.io);
    if (agent.caller) |caller| caller.stop(caller.ctx);
    self.interruptRun();
}

/// Sends the text of every queued prompt back and takes them off the queue.
fn returnQueued(self: *Scheduler) void {
    const gpa = self.agent.gpa;
    const taken = self.queued.items;
    if (taken.len == 0) {
        return;
    }
    defer {
        for (taken) |prompt| gpa.free(prompt);
        self.queued.clearRetainingCapacity();
    }
    var parts: [Agent.max_queued][]const u8 = undefined;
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
fn answer(self: *Scheduler, reply: Reply, result: protocol.core.Response.Result) void {
    self.respond(reply, .{ .result = result });
}

fn fail(self: *Scheduler, reply: Reply, code: protocol.core.Response.Error.Code) void {
    self.respond(reply, .{ .err = .{ .code = code } });
}

fn failMessage(self: *Scheduler, reply: Reply, code: protocol.core.Response.Error.Code, message: []const u8) void {
    const text = self.agent.gpa.dupe(u8, message) catch "";
    self.respond(reply, .{ .err = .{ .code = code, .message = text } });
}

fn sendSession(self: *Scheduler) void {
    const gpa = self.agent.gpa;
    const id = gpa.dupe(u8, self.agent.session_id) catch return;
    const cwd = gpa.dupe(u8, self.agent.cwd) catch {
        gpa.free(id);
        return;
    };
    self.send(.{ .session = .{ .id = id, .cwd = cwd } });
}

fn listSessions(self: *Scheduler, reply: Reply, all: bool) void {
    if (self.ending) return self.fail(reply, .busy);
    const agent = self.agent;
    const root = agent.sessions_root orelse return self.answer(reply, .{ .list_sessions = &.{} });
    const root_copy = agent.gpa.dupe(u8, root) catch return self.fail(reply, .busy);
    const cwd_copy: ?[]u8 = if (all) null else agent.gpa.dupe(u8, agent.cwd) catch {
        agent.gpa.free(root_copy);
        return self.fail(reply, .busy);
    };
    self.workers.concurrent(agent.io, listSessionsWorker, .{ agent, reply, root_copy, cwd_copy }) catch {
        agent.gpa.free(root_copy);
        if (cwd_copy) |path| agent.gpa.free(path);
        return self.fail(reply, .busy);
    };
    self.working += 1;
}

fn listSessionsWorker(agent: *Agent, reply: Reply, root: []u8, cwd: ?[]u8) void {
    defer agent.gpa.free(root);
    defer if (cwd) |path| agent.gpa.free(path);
    const list = sessions.list(agent.gpa, agent.io, root, cwd) catch |err| {
        const msg = agent.gpa.print("cannot list sessions: {t}", .{err}) catch agent.gpa.dupe(u8, "") catch "";
        agent.events.putUncancelable(agent.io, .{ .sessions_listed = .{
            .reply = reply,
            .result = .{ .err = msg },
        } }) catch unreachable;
        return;
    };
    agent.events.putUncancelable(agent.io, .{ .sessions_listed = .{
        .reply = reply,
        .result = .{ .ok = list },
    } }) catch unreachable;
}

fn canSwitchSession(self: *Scheduler) bool {
    return !self.busy() and
        self.keys == 0 and self.deliveries == 0 and self.pending == null and self.restarting == null;
}

const PreparedSession = struct {
    id: []const u8,
    cwd: []const u8,
    journal: *sessions.Journal,
    dir: std.Io.Dir,
    own_dir: ?std.Io.Dir,
    spill: tools.Context.Spill,
    loaded: ?sessions.Loaded = null,

    fn deinit(self: *PreparedSession, gpa: std.mem.Allocator, io: std.Io) void {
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

fn prepareNewSession(self: *Scheduler, err_buf: *[192]u8, err_msg: *[]const u8) !PreparedSession {
    const agent = self.agent;
    const gpa = agent.gpa;
    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(agent.io);
    const dir: std.Io.Dir = if (agent.sessions_root) |root| blk: {
        const opened = sessions.openDir(agent.io, root, agent.cwd) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot open sessions directory: {t}",
                .{err},
            ) catch "cannot open sessions directory";
            return err;
        };
        own_dir = opened;
        break :blk opened;
    } else agent.session_dir.?;

    const id_buf = sessions.newId(agent.io);
    const new_id = try gpa.dupe(u8, &id_buf);
    errdefer gpa.free(new_id);
    const new_cwd = try gpa.dupe(u8, agent.cwd);
    errdefer gpa.free(new_cwd);

    const new_journal = try gpa.create(sessions.Journal);
    errdefer gpa.destroy(new_journal);
    new_journal.create(agent.io, dir, new_id, new_cwd) catch |err| {
        err_msg.* = std.mem.print(
            err_buf,
            "cannot start a session file: {t}",
            .{err},
        ) catch "cannot start a session file";
        return err;
    };
    errdefer new_journal.close();

    const new_spill = try spillFor(gpa, agent.io, dir, new_id);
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
    self: *Scheduler,
    id: []const u8,
    target_cwd: []const u8,
    err_buf: *[192]u8,
    err_msg: *[]const u8,
) !PreparedSession {
    const agent = self.agent;
    const gpa = agent.gpa;

    const new_cwd: []const u8 = if (target_cwd.len > 0 and !std.mem.eql(u8, target_cwd, agent.cwd)) blk: {
        const opened = std.Io.Dir.cwd().openDir(agent.io, target_cwd, .{}) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot open directory {s}: {t}",
                .{ target_cwd, err },
            ) catch "cannot open session directory";
            return err;
        };
        defer opened.close(agent.io);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = real_buf[0 .. opened.realPath(agent.io, &real_buf) catch |err| {
            err_msg.* = std.mem.print(
                err_buf,
                "cannot resolve directory {s}: {t}",
                .{ target_cwd, err },
            ) catch "cannot resolve session directory";
            return err;
        }];
        break :blk try gpa.dupe(u8, real);
    } else try gpa.dupe(u8, agent.cwd);
    errdefer gpa.free(new_cwd);

    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(agent.io);
    const dir: std.Io.Dir = if (agent.sessions_root) |root| blk: {
        const opened = sessions.openDirExisting(agent.io, root, new_cwd) catch |err| {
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
    } else if (target_cwd.len == 0 and agent.session_dir != null)
        agent.session_dir.?
    else {
        err_msg.* = "sessions are not available";
        return error.FileNotFound;
    };

    const new_id = try gpa.dupe(u8, id);
    errdefer gpa.free(new_id);

    const new_journal = try gpa.create(sessions.Journal);
    errdefer gpa.destroy(new_journal);
    var damage: sessions.Damage = .{};
    const loaded = new_journal.open(gpa, agent.io, dir, id, &damage) catch |err| {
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

    const new_spill = try spillFor(gpa, agent.io, dir, new_id);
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

fn newSession(self: *Scheduler, reply: Reply) void {
    const agent = self.agent;
    if (!self.canSwitchSession()) return self.fail(reply, .busy);

    if (agent.session_file == null and agent.session_dir == null) {
        var random_bytes: [16]u8 = undefined;
        agent.io.random(&random_bytes);
        agent.affinity = std.fmt.bytesToHex(random_bytes, .lower);
        // ziglint-ignore: Z026
        if (agent.on_session) |hook| hook.changed(hook.ctx, "", agent.cwd, null) catch {};
        self.resetSession(&.{}, null, 0, .{}, null);
        self.finishSessionSwitch(null, null);
        return self.answer(reply, .new_session);
    }

    var err_buf: [192]u8 = undefined;
    var err_msg: []const u8 = "out of memory";
    var prepared = self.prepareNewSession(&err_buf, &err_msg) catch {
        return self.failMessage(reply, .session_failed, err_msg);
    };
    if (agent.on_session) |hook| {
        hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
            prepared.deinit(agent.gpa, agent.io);
            const msg = std.mem.print(
                &err_buf,
                "cannot update session environment: {t}",
                .{err},
            ) catch "cannot update session environment";
            return self.failMessage(reply, .session_failed, msg);
        };
    }
    self.commitSession(prepared, &.{}, 0, .{}, null);
    self.finishSessionSwitch(null, null);
    self.answer(reply, .new_session);
}

fn switchSession(self: *Scheduler, reply: Reply, id: []const u8, target_cwd: []const u8) void {
    const agent = self.agent;
    const gpa = agent.gpa;
    defer gpa.free(id);
    defer gpa.free(target_cwd);
    if (!self.canSwitchSession()) return self.fail(reply, .busy);
    if (id.len > 0 and std.mem.eql(u8, id, agent.session_id)) {
        return self.answer(reply, .switch_session);
    }

    var err_buf: [192]u8 = undefined;
    var err_msg: []const u8 = "out of memory";
    var prepared = self.prepareSwitchSession(id, target_cwd, &err_buf, &err_msg) catch {
        return self.failMessage(reply, .session_failed, err_msg);
    };
    if (agent.on_session) |hook| {
        hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
            prepared.deinit(gpa, agent.io);
            const msg = std.mem.print(
                &err_buf,
                "cannot switch to directory {s}: {t}",
                .{ prepared.cwd, err },
            ) catch "cannot switch directory";
            return self.failMessage(reply, .session_failed, msg);
        };
    }
    const loaded = prepared.loaded.?;

    // Ownership of `loaded.history` and `loaded.used` transfers to the agent.
    gpa.free(loaded.id);
    const context_tokens: u64 = if (loaded.last_request) |last| last.usage.total() else 0;
    self.commitSession(prepared, loaded.history, context_tokens, loaded.used, loaded.last_request);
    if (loaded.last_request) |last| gpa.free(last.model);

    var unknown_model: ?[]const u8 = null;
    defer if (unknown_model) |name| gpa.free(name);
    var new_selection: ?Agent.Selection = null;
    if (loaded.selection) |saved| {
        defer gpa.free(saved.model);
        agent.status_lock.lockUncancelable(agent.io);
        defer agent.status_lock.unlock(agent.io);
        const usable_index: ?usize = if (models.indexOf(agent.models, saved.model)) |index|
            if (agent.usable(&agent.models[index])) index else null
        else
            null;
        if (usable_index) |index| {
            agent.wanted_level = saved.level;
            const picked: Agent.Selection = .{
                .model = @intCast(index),
                .level = models.clamp(&agent.models[index], saved.level),
                .wanted = saved.level,
            };
            agent.selection.store(picked.pack(), .release);
            new_selection = picked;
        } else {
            unknown_model = gpa.dupe(u8, saved.model) catch null;
        }
    }

    self.finishSessionSwitch(new_selection, unknown_model);
    self.answer(reply, .switch_session);
}

fn commitSession(
    self: *Scheduler,
    prepared: PreparedSession,
    history: []provider.Message,
    context_tokens: u64,
    used: models.Used,
    last_request: ?sessions.Request,
) void {
    const agent = self.agent;
    const gpa = agent.gpa;
    if (agent.session_file) |old| old.close();
    agent.releaseOwnSession();
    agent.own_journal = prepared.journal;
    agent.session_file = prepared.journal;
    agent.own_session_dir = prepared.own_dir;
    agent.session_dir = prepared.dir;
    agent.own_spill = prepared.spill;
    agent.spill = prepared.spill;
    gpa.free(agent.session_id);
    agent.session_id = prepared.id;
    gpa.free(agent.cwd);
    agent.cwd = prepared.cwd;
    self.resetSession(history, prepared.journal, context_tokens, used, last_request);
}

fn resetSession(
    self: *Scheduler,
    history: []provider.Message,
    journal: ?*sessions.Journal,
    context_tokens: u64,
    used: models.Used,
    last_request: ?sessions.Request,
) void {
    const agent = self.agent;
    const gpa = agent.gpa;
    const root = self.root.session.?;
    for (root.history.items) |message| message.deinit(gpa);
    root.history.deinit(gpa);
    root.history = .fromOwnedSlice(history);
    root.journal = journal;
    root.journaled = null;
    root.context_tokens = context_tokens;
    root.seen.deinit();
    root.seen = .init(gpa, agent.cwd);
    root.problem.clearRetainingCapacity();
    agent.resetUsage(used, last_request);

    for (self.pending_events.items) |event| event.deinit(gpa);
    self.pending_events.clearRetainingCapacity();
    self.waiting_for_user = false;
    for (self.unseen.items) |notice| gpa.free(notice.text);
    self.unseen.clearRetainingCapacity();
    if (self.returned) |text| {
        gpa.free(text);
        self.returned = null;
    }
    self.cancelDialogs();
}

fn finishSessionSwitch(self: *Scheduler, selection_changed: ?Agent.Selection, unknown_model: ?[]const u8) void {
    self.sendSession();
    if (selection_changed) |picked| self.announce(picked);
    self.replay();
    if (self.agent.usageReport()) |report| self.send(.{ .usage = report });
    if (unknown_model) |name| {
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(
            &buf,
            "the model {s} of the session is not known",
            .{name},
        ) catch "the model of the session is not known";
        self.sendNotice(.err, msg);
    }
    self.repaint();
    self.publish();
}

fn spillFor(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, id: []const u8) !tools.Context.Spill {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sub_path = try std.Io.Dir.path.join(gpa, &.{ id, "output" });
    errdefer gpa.free(sub_path);
    const path = try std.Io.Dir.path.join(gpa, &.{ buffer[0..try dir.realPath(io, &buffer)], sub_path });
    return .{ .dir = dir, .sub_path = sub_path, .path = path };
}

/// Sends a response to the UI that asked. A UI whose attach is not done
/// gets it after the attach response.
fn respond(self: *Scheduler, reply: Reply, outcome: protocol.core.Response.Outcome) void {
    const message: protocol.core.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
    if (self.isAttached(reply.to)) return self.send(message);
    if (!reply.to.send(message)) message.deinit(self.agent.gpa);
}

/// Sends a message to the attached UI, or to the UI whose attach is not
/// done. Without them, keeps recent notices and returned prompts for the
/// next UI and drops other messages.
fn send(self: *Scheduler, message: protocol.core.Message) void {
    if (self.ui) |outbox| return outbox.put(message, self.budget);
    if (self.pending) |pending| return pending.outbox.put(message, self.budget);
    switch (message) {
        .notice => |notice| self.keepUnseen(notice),
        .prompts_returned => |returned| self.keepReturned(returned.text),
        else => message.deinit(self.agent.gpa),
    }
}

/// Keeps returned prompts, which it owns, for the next UI.
fn keepReturned(self: *Scheduler, text: []const u8) void {
    const gpa = self.agent.gpa;
    const old = self.returned orelse {
        self.returned = text;
        return;
    };
    defer gpa.free(text);
    self.returned = std.mem.join(gpa, "\n\n", &.{ old, text }) catch return;
    gpa.free(old);
}

/// Keeps a notice, which it owns, for the next UI, or frees it.
fn keepUnseen(self: *Scheduler, notice: Notice) void {
    if (self.unseen.items.len < max_unseen) {
        if (self.unseen.append(self.agent.gpa, notice)) return else |_| {}
    }
    self.agent.gpa.free(notice.text);
}

fn sendNotice(self: *Scheduler, kind: Notice.Kind, text: []const u8) void {
    const copy = self.agent.gpa.dupe(u8, text) catch return;
    self.send(.{ .notice = .{ .kind = kind, .text = copy } });
}

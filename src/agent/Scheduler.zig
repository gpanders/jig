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
const Notice = protocol.Notice;
const Request = protocol.Request;
const UiSink = protocol.Sink(protocol.Message, .blocking);

const Core = @import("agent.zig").Core;
const Outbox = @import("Outbox.zig");
const Session = @import("Session.zig");
const Agents = @import("Agents.zig");
const Run = @import("Run.zig");

const Scheduler = @This();

core: *Core,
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
/// When the run that the UI shows started, in Unix milliseconds. Null
/// while idle.
run_started_ms: ?i64 = null,
/// The prompts of a run whose `run_start` hooks run.
starting: ?Core.Prompts = null,
/// How many times in a row `before_run_end` hooks continued the run.
continues: u8 = 0,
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
/// The core stops. The scheduler ends once its work ended.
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
/// The replies that handlers of dialogs, other than those of the core, have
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
/// The activity that the UI shows.
display: ui_status.ActivityDisplay = .{ .delay_ms = 0, .hold_ms = 0 },
/// The text of the activity of the run, as a tool set it. Null for "Working".
activity_text: ?[]const u8 = null,
catalog: Core.CatalogState = .idle,
/// The UI whose ui_attach hooks run.
pending: ?PendingAttach = null,
/// Tells an attach from the attaches before it.
attach_seq: u32 = 0,

/// Pending attach waiting on `ui_attach` hooks. Its outbox holds the
/// messages for the UI until the response goes first.
const PendingAttach = struct {
    id: protocol.RequestId,
    outbox: *Outbox,
    session: protocol.Session,
};

/// How many times in a row `before_run_end` hooks can continue a run.
pub const max_continues = 8;

const Restarting = struct {
    seq: u32,
    /// The UI refused a message, so it may not have the response.
    refused: bool = false,
};

pub const Reply = struct { id: protocol.RequestId, to: UiSink };

/// One agent of the tree: its session and the state of its run.
pub const Agent = struct {
    /// Null while a worker holds the session.
    session: ?*Session,
    run: ?Run = null,
    /// Waits until a subagent's run ends. Null for the root session.
    spawn: ?*Core.Spawn = null,
};

const Streaming = struct {
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// `tool_call` messages.
    calls: std.ArrayList(protocol.Message) = .empty,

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

/// A session that a worker gives back, and the agent it belongs to.
pub const Returned = struct { agent: *Agent, session: *Session };

/// A worker's answer to one of the returned session's jobs.
pub const Answer = struct { returned: Returned, event: Run.Event };

const OpenDialog = struct { id: u32, handler: Core.DialogHandler };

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

pub fn main(core: *Core, root: Session) void {
    var root_session = root;
    defer root_session.deinit();
    var root_agent: Agent = .{ .session = &root_session };
    var buffer: [Core.max_queued][]const u8 = undefined;
    var self: Scheduler = .{
        .core = core,
        .queued = .initBuffer(&buffer),
    };
    self.agents.init(core.gpa, &root_agent);
    defer self.agents.deinit();
    std.debug.assert(self.display.current() == null);
    defer self.streaming.deinit(core.gpa);
    defer if (self.option_functions) |options| core.gpa.free(options);
    defer core.gpa.free(self.shown_options);
    defer self.open_dialogs.deinit(core.gpa);
    defer actions.freeList(core.gpa, self.custom_actions);
    self.refreshCustomActions();
    self.publish();
    while (self.goesOn()) {
        const queues = .{ .requests = &core.inbox, .events = &core.events };
        const taken = core.doorbell.select(core.io, queues, self.nextDeadline()) catch |err| switch (err) {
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
                defer attached.deinit(core.gpa);
                self.working -= 1;
                self.finishAttach(attached);
            },
            .done => {
                self.working -= 1;
                self.clearCall();
                self.finish();
            },
            .started => {
                self.working -= 1;
                const prompts = self.starting.?;
                self.starting = null;
                self.beginRun(prompts);
            },
            .ending => |prompts| {
                self.working -= 1;
                self.continueWith(prompts);
            },
            .run => |answered| {
                self.working -= 1;
                self.restore(answered.returned);
                self.workerAnswered(answered.returned.agent, answered.event);
            },
            .calls_ended => |returned| {
                self.working -= 1;
                self.restore(returned);
                self.workerAnswered(returned.agent, recordCalls(returned.agent));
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
                self.core.wanted_level = selected.wanted;
                self.announce(selected);
                self.checkModelAgain();
            },
            .rebound => {
                self.sendBindings();
                self.refreshCustomActions();
                self.publish();
                self.repaint();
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
                self.working -= 1;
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
            .dialog_close => |id| if (self.dialogIndex(id)) |index| {
                const before = self.blockedReason();
                _ = self.open_dialogs.orderedRemove(index);
                self.send(.{ .dialog_close = id });
                if (self.blockedReason() != before) self.sendStatus();
            },
        }
    }
    self.workers.await(core.io) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
    std.debug.assert(self.agents.all().len == 1);
    self.clearCall();
    for (self.pending_events.items) |event| event.deinit(core.gpa);
    self.pending_events.deinit(core.gpa);
    for (self.unseen.items) |notice| core.gpa.free(notice.text);
    self.unseen.deinit(core.gpa);
    if (self.returned) |text| core.gpa.free(text);
    if (self.activity_text) |text| core.gpa.free(text);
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
        if (self.core.gpa.dupe(u8, self.shown_options)) |copy| {
            self.send(.{ .options = .{ .text = copy } });
        } else |_| {}
    }
    if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
    self.announce(self.selection());
    if (self.core.vars) |vars| if (vars.snapshot(self.core.gpa)) |all| {
        if (all.len > 0) self.send(.{ .vars = .{ .text = all } }) else self.core.gpa.free(all);
    } else |_| {};
}

/// An outbox for `sink` whose writer runs, or null when no task is free.
fn openOutbox(self: *Scheduler, sink: UiSink, seq: u32) ?*Outbox {
    const core = self.core;
    const report = core.outboxReport();
    const outbox = Outbox.create(core.gpa, core.io, sink, seq, core.outbox_bytes, report) catch return null;
    self.workers.concurrent(core.io, Outbox.write, .{outbox}) catch |err| switch (err) {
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
    if (self.activity_text) |old| self.core.gpa.free(old);
    self.activity_text = text;
    self.showActivity();
}

/// Sends the activity when it changed.
fn showActivity(self: *Scheduler) void {
    const core = self.core;
    const wanted: ?ui_status.Activity = switch (self.catalog) {
        .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
        .idle => if (self.compacting) .{
            .text = "Compacting",
        } else if (self.running) .{ .text = self.activity_text orelse "Working" } else null,
    };
    const now = std.Io.Clock.awake.now(core.io).toMilliseconds();
    if (self.display.update(now, wanted).changed) {
        self.sendStatus();
        self.repaint();
    }
}

fn fromNow(io: std.Io, delay_ms: i64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromMilliseconds(delay_ms), .clock = .awake });
}

fn nextDeadline(self: *const Scheduler) ?std.Io.Clock.Timestamp {
    return self.refresh_at;
}

fn timersExpired(self: *Scheduler) void {
    const now = std.Io.Clock.awake.now(self.core.io).nanoseconds;
    if (self.refresh_at) |at| if (at.raw.nanoseconds <= now) {
        self.refresh_at = null;
        self.repaint();
    };
}

fn blockedReason(self: *const Scheduler) ?protocol.Status.Reason {
    if (self.open_dialogs.items.len == 0) return null;
    const top = self.open_dialogs.items[self.open_dialogs.items.len - 1];
    return if (top.handler.deliver == Core.confirmReply) .permission else .question;
}

/// Tells the UI the current core status.
fn sendStatus(self: *Scheduler) void {
    var status: protocol.Status = .{ .blocked = self.blockedReason() };
    if (self.run_started_ms) |ms| status.run = .{ .started_ms = ms };
    if (self.display.current()) |shown| {
        const text = self.core.gpa.dupe(u8, shown.text) catch return;
        status.activity = .{ .text = text, .progress = shown.progress };
    }
    self.send(.{ .status = status });
}

/// Tells the UI that a run started now.
fn showRun(self: *Scheduler) void {
    const now = std.Io.Clock.real.now(self.core.io).toMilliseconds();
    self.run_started_ms = now;
    self.sendStatus();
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
    const core = self.core;
    const job = self.makePaintJob() catch return;
    job.seq = outbox.seq;
    job.options = job.arena.allocator().dupe(u8, options) catch {
        job.deinit(core.gpa);
        return;
    };
    // Without a task, the options stay as they are.
    self.workers.concurrent(core.io, Core.paintWorker, .{ core, job }) catch {
        job.deinit(core.gpa);
        return;
    };
    self.working += 1;
    self.painting = true;
}

fn makePaintJob(self: *Scheduler) std.mem.Allocator.Error!*Core.PaintJob {
    const core = self.core;
    const job = try core.gpa.create(Core.PaintJob);
    job.arena = .init(core.gpa);
    errdefer job.deinit(core.gpa);
    const arena = job.arena.allocator();
    const now = core.chosen();
    const level: ?models.Level = if (now) |known| if (models.reasons(known.entry))
        known.selection.level
    else
        null else null;
    var status: ui_status.Status = .{
        .model = if (now) |known| try arena.dupe(u8, known.name) else "",
        .level = level,
        .cwd = try arena.dupe(u8, core.cwd),
        .home = if (core.home) |home| try arena.dupe(u8, home) else null,
        .now_ms = @intCast(@divTrunc(std.Io.Clock.real.now(core.io).nanoseconds, std.time.ns_per_ms)),
    };
    try core.fillUsage(arena, &status);
    status.actions = try core.statusActions(arena);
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
fn finishPaint(self: *Scheduler, done: Core.Painted) void {
    const gpa = self.core.gpa;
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
    const gpa = self.core.gpa;
    const kept = try gpa.dupe(u8, options);
    errdefer gpa.free(kept);
    const sent = try gpa.dupe(u8, options);
    gpa.free(self.shown_options);
    self.shown_options = kept;
    self.send(.{ .options = .{ .text = sent } });
}

/// Paints again at `expires`, in ms since the epoch, or not before
/// `Core.min_refresh_ms` from now.
fn refreshAt(self: *Scheduler, expires: ?i64) void {
    const io = self.core.io;
    const at = expires orelse return;
    const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    const delay_ms = @max(at - now, Core.min_refresh_ms);
    self.refresh_at = fromNow(io, delay_ms);
}

/// Tracks the active tool call from its messages so actions route
/// without locking.
fn observe(self: *Scheduler, message: protocol.Message) void {
    switch (message) {
        .tool_start => |start| {
            self.clearCall();
            const gpa = self.core.gpa;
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
        .thinking_delta => |delta| self.streaming.thinking.appendSlice(self.core.gpa, delta) catch return,
        .text_delta => |delta| self.streaming.text.appendSlice(self.core.gpa, delta) catch return,
        .tool_call => |call| if (call.parent == null) {
            const gpa = self.core.gpa;
            const copy: protocol.Message = .{ .tool_call = wire.own(@TypeOf(call), gpa, call) catch return };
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
fn openDialog(self: *Scheduler, dialog: dialogs.Dialog, handler: Core.DialogHandler) void {
    const gpa = self.core.gpa;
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
fn deliver(self: *Scheduler, handler: Core.DialogHandler, dialog_reply: dialogs.Reply) void {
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
fn cancelDialogs(self: *Scheduler) void {
    const before = self.blockedReason();
    for (self.open_dialogs.items) |open| {
        self.deliver(open.handler, .{ .id = open.id, .answer = .cancel });
        self.send(.{ .dialog_close = open.id });
    }
    self.open_dialogs.clearRetainingCapacity();
    if (before != null) self.sendStatus();
}

fn clearCall(self: *Scheduler) void {
    if (self.call) |call| call.deinit(self.core.gpa);
    self.call = null;
}

fn refreshCustomActions(self: *Scheduler) void {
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

/// Tells the core, the UI and the footer which actions can run now, when
/// that changed.
fn publish(self: *Scheduler) void {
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
    if (!builtin_same) self.repaint();
}

fn sendActions(self: *Scheduler) void {
    const copy = actions.copyList(self.core.gpa, self.core.available) catch return;
    self.send(.{ .actions = copy });
}

fn sendBindings(self: *Scheduler) void {
    if (self.bindingsMessage()) |message| self.send(message);
}

/// The key bindings for the UI, or null when memory runs out.
fn bindingsMessage(self: *Scheduler) ?protocol.Message {
    const gpa = self.core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = self.core.bindings.snapshot(arena) catch return null;
    const list = gpa.alloc(protocol.Binding, all.len) catch return null;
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
        (protocol.Message{ .bindings = list[0..made] }).deinit(gpa);
        return null;
    }
    return .{ .bindings = list };
}

/// Runs the action `name` of the core with the arguments `args_json`,
/// which may be empty. Returns false when it cannot run now.
fn runAction(self: *Scheduler, name: []const u8, args_json: []const u8) bool {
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
    const call = self.call orelse return false;
    for (call.actions, 0..) |action, index| {
        if (!std.mem.eql(u8, action.name, name)) continue;
        const put = core.actions.putUncancelable(core.io, &.{@intCast(index)}, 0) catch 0;
        return put == 1;
    }
    return false;
}

/// Ends the run and stops the functions of keys. False when neither runs.
fn interrupt(self: *Scheduler) bool {
    const core = self.core;
    if (!self.running and self.keys == 0) return false;
    if (self.keys > 0) if (core.caller) |caller| caller.stop(caller.ctx);
    if (self.running) {
        core.abort.set(core.io);
        self.interruptRun();
    }
    return true;
}

const ActionRun = enum { ran, unknown, busy };

fn runNamedAction(self: *Scheduler, name: []const u8, args_json: []const u8) ActionRun {
    if (self.runAction(name, args_json)) return .ran;
    const core = self.core;
    const caller = core.caller orelse return .unknown;
    const lookup = caller.lookup orelse return .unknown;
    const function = lookup(caller.ctx, name) orelse return .unknown;
    caller.call(caller.ctx, function, args_json, core.endedKey()) catch return .busy;
    self.keys += 1;
    self.publish();
    return .ran;
}

/// Executes the action bound to `binding_id`.
fn press(self: *Scheduler, reply: Reply, binding_id: u32) void {
    const core = self.core;
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    const binding = (core.bindings.get(arena_state.allocator(), binding_id) catch null) orelse
        return self.fail(reply, .unknown_action);
    switch (binding.action) {
        .function => |function| {
            const caller = core.caller orelse return self.fail(reply, .unknown_action);
            caller.call(caller.ctx, function, binding.args_json, core.endedKey()) catch {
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
            request.deinit(self.core.gpa);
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
            if (self.core.restart == null) return self.fail(reply, .restart_failed);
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
            defer self.core.gpa.free(action.name);
            defer self.core.gpa.free(action.args.text);
            switch (self.runNamedAction(action.name, action.args.text)) {
                .ran => self.answer(reply, .run_action),
                .busy => self.fail(reply, .busy),
                .unknown => self.fail(reply, .unknown_action),
            }
        },
        .dialog_reply => |dialog_reply| {
            const index = self.dialogIndex(dialog_reply.id) orelse {
                dialog_reply.deinit(self.core.gpa);
                return self.fail(reply, .unknown_action);
            };
            const before = self.blockedReason();
            const handler = self.open_dialogs.orderedRemove(index).handler;
            self.answer(reply, .dialog_reply);
            self.send(.{ .dialog_close = dialog_reply.id });
            if (self.blockedReason() != before) self.sendStatus();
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
        .interrupt => {
            self.answer(reply, .interrupt);
            _ = self.interrupt();
        },
        .set_model => |name| {
            defer self.core.gpa.free(name);
            const index = models.indexOf(self.core.models, name) orelse return self.fail(reply, .unknown_model);
            if (!self.selectable(index)) {
                return self.fail(reply, .unknown_model);
            }
            self.selectModel(reply, .set_model, index);
        },
        .set_thinking => |level| {
            const current = self.selection();
            if (current.isNone()) return self.fail(reply, .no_model);
            self.core.wanted_level = level;
            const entry = &self.core.models[current.model];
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
    const jobs_run = if (self.core.jobs) |jobs| jobs.running() > 0 else false;
    return self.running or self.queued.items.len > 0 or jobs_run;
}

/// Replaces the core, or tells why it cannot.
fn restart(self: *Scheduler) void {
    var buffer: [128]u8 = undefined;
    if (self.busy()) return self.sendNotice(.err, "cannot restart: busy");
    const replace = self.core.restart.?;
    const current = self.selection();
    const model = if (current.isNone()) null else self.core.full_names[current.model];
    const err = replace.run(replace.ctx, self.core.session_id, model, current.wanted);
    self.sendNotice(.err, std.mem.print(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
}

fn selection(self: *Scheduler) Core.Selection {
    return .unpack(self.core.selection.load(.acquire));
}

fn selectable(self: *Scheduler, index: usize) bool {
    return self.core.usable(&self.core.models[index]);
}

/// Takes the place of the models with `entries`, as `Core.replaceModels` says.
fn replaceModels(
    self: *Scheduler,
    entries: []const models.Entry,
    full_names: []const []const u8,
    fallback: []const u8,
) void {
    const core = self.core;
    if (entries.len > std.math.maxInt(u16)) return self.sendNotice(.err, "the new list has too many models");
    const old_name, const kept, const selected = swap: {
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        const now = self.selection();
        const old_name = if (now.isNone()) "" else core.full_names[now.model];
        // A model whose catalog has not come yet keeps waiting.
        const kept = for (full_names, entries, 0..) |name, *entry, at| {
            if (std.mem.eql(u8, name, old_name)) break if (core.providerOf(entry) != null) at else null;
        } else null;
        const given = if (models.indexOf(
            entries,
            fallback,
        )) |at| if (core.usable(&entries[at])) at else null else null;
        const index = kept orelse given orelse for (entries, 0..) |*entry, at| {
            if (core.usable(entry)) break at;
        } else break :swap .{ old_name, kept, null };
        const selected: Core.Selection = .{
            .model = @intCast(index),
            .level = models.clamp(&entries[index], now.wanted),
            .wanted = now.wanted,
        };
        core.models = entries;
        core.full_names = full_names;
        core.selection.store(selected.pack(), .release);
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
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
    self.announce(now);
    self.publish();
}

/// Selects a model, at the level nearest to the one the user asked for.
fn selectModel(self: *Scheduler, reply: Reply, method: std.meta.Tag(Request.Method), index: usize) void {
    self.select(reply, method, .{
        .model = @intCast(index),
        .level = models.clamp(&self.core.models[index], self.core.wanted_level),
        .wanted = self.core.wanted_level,
    });
}

/// Makes `selected` the selection of the next request, tells the UI and
/// then answers the request that asked for it.
fn select(self: *Scheduler, reply: Reply, method: std.meta.Tag(Request.Method), selected: Core.Selection) void {
    self.core.selection.store(selected.pack(), .release);
    defer self.answer(reply, .done(method));
    self.announce(selected);
}

fn announce(self: *Scheduler, selected: Core.Selection) void {
    self.repaint();
    if (selected.isNone()) return;
    const entry = &self.core.models[selected.model];
    const model = self.core.gpa.dupe(u8, self.core.full_names[selected.model]) catch return;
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
    const gpa = self.core.gpa;
    for (self.pending_events.items) |event| {
        const copy = wire.own(
            @FieldType(protocol.Message, "event"),
            gpa,
            .{ .source = event.source, .text = event.text },
        ) catch continue;
        self.send(.{ .event = copy });
    }
    for (self.queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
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
                const raw: sessions.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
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
fn attach(self: *Scheduler, reply: Reply, request: @FieldType(Request.Method, "attach")) void {
    const core = self.core;
    const gpa = core.gpa;
    const id = reply.id;
    const ui = reply.to;
    const refused: ?protocol.Response.Error.Code = if (request.version != protocol.version)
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
    if (request.options.text.len > 0 or request.actions.len > 0) hooks: {
        const paint = self.makePaintJob() catch break :hooks;
        const hooks: Core.Attach = .{
            .seq = seq,
            .name = request.name,
            .options = request.options.text,
            .actions = request.actions,
            .paint = paint,
        };
        if (self.workers.concurrent(core.io, Core.attachWorker, .{ core, hooks })) {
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
        .options = request.options.text,
        .actions = request.actions,
    });
}

/// Sends the core's state to a UI on attach or resync.
fn greet(self: *Scheduler, with_replay: bool) void {
    self.sendStatus();
    if (with_replay) self.replay();
    // After the replay, so that replay_start does not clear it.
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
    if (self.returned) |text| {
        self.returned = null;
        self.send(.{ .prompts_returned = .{ .count = 0, .text = text } });
    }
    for (self.core.notices) |notice| self.sendNotice(notice.kind, notice.text);
    for (self.unseen.items) |notice| self.send(.{ .notice = notice });
    self.unseen.clearRetainingCapacity();
    self.sendActions();
}

/// Registers the default keys of the actions of the UI, replies to its
/// attach with its options and the bindings, then attaches it. No-op if it
/// is no longer pending.
fn finishAttach(self: *Scheduler, attached: Core.Attached) void {
    const gpa = self.core.gpa;
    const pending = self.pending orelse return;
    if (pending.outbox.seq != attached.seq) return;
    self.pending = null;
    self.core.bindings.bindUi(attached.name, attached.actions) catch |err| switch (err) {
        // The UI attaches without the default keys of its actions.
        error.OutOfMemory => {},
    };
    var session_reply = pending.session;
    session_reply.options = .{ .text = gpa.dupe(u8, attached.options) catch "" };
    self.keepOptions(attached);
    if (self.bindingsMessage()) |bindings| pending.outbox.putFirst(bindings);
    const outcome: protocol.Response.Outcome = .{ .result = .{ .attach = session_reply } };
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
fn keepOptions(self: *Scheduler, attached: Core.Attached) void {
    const gpa = self.core.gpa;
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
    const gpa = self.core.gpa;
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
    for (self.core.notices) |startup| {
        if (startup.kind == notice.kind and std.mem.eql(u8, startup.text, notice.text)) return true;
    }
    return false;
}

/// A copy of the session for a UI. Empty when memory runs out, because
/// the attach must still get its answer.
fn describeSession(self: *Scheduler) protocol.Session {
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
    const home: ?[]const u8 = if (self.core.home) |home| gpa.dupe(u8, home) catch null else null;
    return .{
        .id = id,
        .pid = self.core.pid,
        .model = model,
        .level = if (entry) |known| if (models.reasons(known)) selected.level else null else null,
        .cwd = cwd,
        .home = home,
        .models = self.choices() catch &.{},
        .vars = .{ .text = if (self.core.vars) |vars| vars.snapshot(gpa) catch "" else "" },
    };
}

/// The models that can be selected, with their levels, in `gpa`.
fn choices(self: *Scheduler) std.mem.Allocator.Error![]const protocol.Session.Choice {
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

fn detach(self: *Scheduler, reply: Reply) void {
    const response: protocol.Message = .{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } };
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
    const gpa = self.core.gpa;
    if (event.dupe(gpa)) |shown| {
        self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
    } else |_| {}
    if (self.stopping) return event.deinit(gpa);
    self.pending_events.append(gpa, event) catch return event.deinit(gpa);
    if (!self.running and !self.waiting_for_user and !self.selection().isNone()) {
        self.showRun();
        self.startRun(.{}, false);
    }
}

/// Starts a run with `prompts`. A run that `continues` the one before
/// skips the `run_start` hooks.
fn startRun(self: *Scheduler, prompts: Core.Prompts, continues: bool) void {
    std.debug.assert(!self.running);
    std.debug.assert(self.agents.root().run == null);
    const core = self.core;
    const gpa = core.gpa;
    self.setActivityText(null);
    core.abort.reset();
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
    if (!continues and core.registry.hasRunStart()) {
        if (self.workers.concurrent(core.io, workStart, .{core})) {
            self.working += 1;
            self.starting = prompts;
            return;
        } else |_| {}
    }
    self.beginRun(prompts);
}

/// Sends the first request of the run that `startRun` set up.
fn beginRun(self: *Scheduler, prompts: Core.Prompts) void {
    self.agents.root().session.?.out = self.ownSink();
    self.addInput(prompts) catch {
        self.endRun(self.agents.root(), .out_of_memory);
        return;
    };
    _ = self.advance(self.agents.root(), null);
}

/// Takes ownership of `self.held` and `prompts`.
fn addInput(self: *Scheduler, prompts: Core.Prompts) !void {
    self.addEvents() catch |err| {
        for (prompts.items()) |prompt| self.core.gpa.free(prompt);
        return err;
    };
    try self.agents.root().session.?.addPrompts(prompts.items());
}

/// Adds events to the root session's history.
fn addEvents(self: *Scheduler) !void {
    const gpa = self.core.gpa;
    defer self.pending_events.clearRetainingCapacity();
    for (self.pending_events.items, 0..) |event, index| {
        self.agents.root().session.?.addEvent(event) catch |err| {
            for (self.pending_events.items[index + 1 ..]) |rest| rest.deinit(gpa);
            return err;
        };
    }
}

/// Drives a subagent's run until it ends, then wakes `spawn`.
fn startChild(self: *Scheduler, spawn: *Core.Spawn) void {
    if (self.core.abort.isSet()) return endSpawn(spawn, .done);
    if (self.agents.all().len - 1 >= self.core.subagents.max) return endSpawn(spawn, .full);
    const gpa = self.core.gpa;
    const child = gpa.create(Agent) catch return endSpawn(spawn, .out_of_memory);
    child.* = .{
        .session = spawn.session,
        .run = .{ .max_retries = self.core.retry.max_retries },
        .spawn = spawn,
    };
    self.agents.add(child) catch {
        gpa.destroy(child);
        return endSpawn(spawn, .out_of_memory);
    };
    child.session.?.run_context = .{ .waited = null, .prompt_arena = .init(gpa) };
    child.session.?.out = self.ownSink();
    _ = self.advance(child, null);
}

fn endSpawn(spawn: *Core.Spawn, outcome: Core.Spawn.Outcome) void {
    const io = spawn.session.core.io;
    spawn.outcome = outcome;
    spawn.ended.set(io);
}

const Step = union(enum) {
    next: Run.Event,
    ended,
};

/// Advances `agent` through `initial` (or `begin` when null). Returns false
/// if the run ended (and `agent` was freed for a subagent).
fn advance(self: *Scheduler, agent: *Agent, initial: ?Run.Event) bool {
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

fn execute(self: *Scheduler, agent: *Agent, commands: []const Run.Command) ?Step {
    for (commands) |command| switch (command) {
        .compact, .wait_tools, .prepare, .stream, .wait_retry => {
            if (self.runCommand(agent, command)) |event| return .{ .next = event };
            return null;
        },
        .call => |index| {
            if (self.startCalls(agent, index)) |event| return .{ .next = event };
            return null;
        },
        .add_prompts => {
            // After an interrupt, queued prompts return to the user instead of steering.
            if (agent == self.agents.root() and !self.core.abort.isSet()) {
                agent.session.?.addPrompts(self.takeQueued().items()) catch return .{ .next = .out_of_memory };
            }
        },
        .add_events => if (agent == self.agents.root()) {
            self.addEvents() catch return .{ .next = .out_of_memory };
        },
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

fn runCommand(self: *Scheduler, agent: *Agent, command: Run.Command) ?Run.Event {
    const io = self.core.io;
    const session = handOff(agent);
    self.workers.concurrent(io, worker, .{ agent, session, command }) catch {
        self.restore(.{ .agent = agent, .session = session });
        session.notify(.err, "no task is free to run the request");
        return .out_of_memory;
    };
    self.working += 1;
    return null;
}

/// Moves `agent`'s session to a worker. The scheduler cannot reach it until
/// `restore` puts it back.
fn handOff(agent: *Agent) *Session {
    const session = agent.session.?;
    agent.session = null;
    // The worker sends through the core's sink. The scheduler's sink is for the scheduler's task.
    session.out = null;
    return session;
}

fn restore(self: *Scheduler, returned: Returned) void {
    std.debug.assert(returned.agent.session == null);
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
    session.runBatch(&session.batch.?);
    const returned: Returned = .{ .agent = agent, .session = session };
    core.events.putUncancelable(core.io, .{ .calls_ended = returned }) catch unreachable;
}

fn workStart(core: *Core) void {
    core.registry.runStart(core.notifier());
    core.events.putUncancelable(core.io, .started) catch unreachable;
}

fn workBeforeEnd(core: *Core) void {
    var arena_state: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena_state.deinit();
    var returned: std.ArrayList([]const u8) = .empty;
    const arena = arena_state.allocator();
    core.registry.beforeRunEnd(arena, core.notifier(), &returned) catch returned.clearRetainingCapacity();
    var prompts: Core.Prompts = .{};
    for (returned.items) |prompt| {
        if (prompts.len == prompts.buffer.len) break;
        prompts.buffer[prompts.len] = core.gpa.dupe(u8, prompt) catch break;
        prompts.len += 1;
    }
    core.events.putUncancelable(core.io, .{ .ending = prompts }) catch unreachable;
}

fn workEnd(core: *Core) void {
    core.registry.runEnd(core.notifier());
    core.events.putUncancelable(core.io, .done) catch unreachable;
}

/// Gives each run an interrupt. While a worker holds a session, its run gets
/// the interrupt with the worker's answer. The abort makes the worker end early.
fn interruptRun(self: *Scheduler) void {
    self.interruptOne(self.agents.root());
    var index = self.agents.all().len;
    while (index > 1) {
        index -= 1;
        self.interruptOne(self.agents.all()[index]);
    }
}

fn interruptOne(self: *Scheduler, agent: *Agent) void {
    if (agent.run == null or agent.session == null) return;
    _ = self.advance(agent, .interrupt);
}

fn startCalls(self: *Scheduler, agent: *Agent, index: u32) ?Run.Event {
    const core = self.core;
    const session = agent.session.?;
    std.debug.assert(session.batch == null);
    std.debug.assert(index < session.run_context.?.stream.?.kept_calls.len);
    std.debug.assert(!core.abort.isSet());
    session.batch = Session.Batch.init(session, index) catch return .out_of_memory;
    const batch = &session.batch.?;
    if (session.parent == null) {
        // An action that came after the last call ended is not for this one. Drop it
        // before tool_start publishes this call's actions, so no new action is dropped.
        var stale: [4]u8 = undefined;
        _ = core.actions.getUncancelable(core.io, &stale, 0) catch 0;
    }
    for (batch.calls) |call| {
        // ziglint-ignore: Z026
        session.sendStart(batch.stream, call) catch {};
    }
    _ = handOff(agent);
    self.workers.concurrent(core.io, workBatch, .{ agent, session }) catch {
        const text = "not run: no task is free to run the call";
        for (batch.results) |*outcome| outcome.result = tools.plainResult(outcome.arena.allocator(), text, true);
        self.restore(.{ .agent = agent, .session = session });
        return recordCalls(agent);
    };
    self.working += 1;
    return null;
}

fn recordCalls(agent: *Agent) Run.Event {
    const session = agent.session.?;
    var batch = session.batch.?;
    session.batch = null;
    defer batch.deinit();
    session.recordBatch(&batch) catch return .out_of_memory;
    return .{ .called = @intCast(batch.calls.len) };
}

fn workerAnswered(self: *Scheduler, agent: *Agent, event: Run.Event) void {
    // The reply goes to the session file in this step, or is dropped.
    if (agent == self.agents.root() and event == .streamed) self.streaming.clear(self.core.gpa);
    if (agent.run == null) return self.compacted(event);
    if (self.core.abort.isSet() and !agent.run.?.interrupted and event != .out_of_memory) {
        if (!self.advance(agent, .interrupt)) return;
    }
    var next = event;
    if (agent == self.agents.root() and next == .streamed and next.streamed == .finished) {
        next.streamed.finished.events_pending = self.pending_events.items.len > 0;
    }
    _ = self.advance(agent, next);
}

/// Ends a manual compaction.
fn compacted(self: *Scheduler, event: Run.Event) void {
    const root = self.agents.root();
    if (event == .out_of_memory) return self.endRun(root, .out_of_memory);
    _ = root.session.?.execute(.record_summary) catch return self.endRun(root, .out_of_memory);
    if (self.core.abort.isSet()) self.sendNotice(.interrupted, "interrupted");
    self.endRun(root, .done);
}

fn checkModelAgain(self: *Scheduler) void {
    self.checkModel(self.agents.root());
    var index = self.agents.all().len;
    while (index > 1) {
        index -= 1;
        self.checkModel(self.agents.all()[index]);
    }
}

fn checkModel(self: *Scheduler, agent: *Agent) void {
    const run = agent.run orelse return;
    if (run.state != .waiting_model) return;
    _ = self.advance(agent, .{ .model = agent.session.?.checkModel() });
}

fn endRun(self: *Scheduler, agent: *Agent, outcome: Run.Outcome) void {
    const core = self.core;
    agent.run = null;
    agent.session.?.release();
    agent.session.?.out = null;
    if (agent.spawn) |spawn| {
        self.agents.remove(agent);
        core.gpa.destroy(agent);
        return endSpawn(spawn, switch (outcome) {
            .done => .done,
            .out_of_memory => .out_of_memory,
        });
    }
    if (outcome == .out_of_memory) self.sendNotice(.err, "out of memory");
    self.streaming.clear(core.gpa);
    if (self.waited) |name| core.gpa.free(name);
    self.waited = null;
    if (self.continueRun()) return;
    if (self.askBeforeEnd()) return;
    self.runEndHooks();
}

fn runEndHooks(self: *Scheduler) void {
    const core = self.core;
    self.workers.concurrent(core.io, workEnd, .{core}) catch return self.finish();
    self.working += 1;
}

/// Runs the `before_run_end` hooks on a worker. False when they do not run:
/// after an interrupt, or once they continued the run too often in a row.
fn askBeforeEnd(self: *Scheduler) bool {
    const core = self.core;
    if (core.abort.isSet() or self.stopping or !core.registry.hasBeforeRunEnd()) return false;
    if (self.continues >= max_continues) {
        self.sendNotice(.info, std.fmt.comptimePrint(
            "before_run_end hooks continued the run {d} times in a row, so it ends",
            .{max_continues},
        ));
        return false;
    }
    self.workers.concurrent(core.io, workBeforeEnd, .{core}) catch return false;
    self.working += 1;
    return true;
}

/// Continues the run with the prompts of `before_run_end` hooks, or ends it
/// when there are none. Takes ownership of `prompts`.
fn continueWith(self: *Scheduler, prompts: Core.Prompts) void {
    const gpa = self.core.gpa;
    if (prompts.len == 0 or self.core.abort.isSet() or self.stopping) {
        for (prompts.items()) |prompt| gpa.free(prompt);
        return self.runEndHooks();
    }
    self.continues += 1;
    for (prompts.items()) |prompt| {
        const shown = gpa.dupe(u8, prompt) catch continue;
        self.send(.{ .user_message = shown });
    }
    self.running = false;
    self.startRun(prompts, true);
}

fn ownSink(self: *Scheduler) UiSink {
    return .{ .ctx = self, .sendFn = sendOwn };
}

fn sendOwn(ctx: *anyopaque, message: protocol.Message) bool {
    const self: *Scheduler = @ptrCast(@alignCast(ctx));
    self.observe(message);
    self.send(message);
    return true;
}

fn startCompact(self: *Scheduler, args_json: []const u8) bool {
    std.debug.assert(!self.running);
    std.debug.assert(self.agents.root().session.?.run_context == null);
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
    core.abort.reset();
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

fn submit(self: *Scheduler, reply: Reply, prompt: []const u8) void {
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
    if (self.running) self.publish();
    self.answer(reply, .submit);
    if (!self.running) {
        self.showRun();
        self.startRun(self.takeQueued(), false);
    }
}

/// Drains all queued prompts and emits `prompt_start` for each.
fn takeQueued(self: *Scheduler) Core.Prompts {
    var taken: Core.Prompts = .{ .len = self.queued.items.len };
    @memcpy(taken.buffer[0..taken.len], self.queued.items);
    self.queued.clearRetainingCapacity();
    if (taken.len > 0) self.continues = 0;
    for (taken.items()) |_| self.send(.prompt_start);
    self.publish();
    return taken;
}

/// Starts the next run at once when prompts or events wait, so the run goes
/// on without `run_end`. False after an interrupt.
fn continueRun(self: *Scheduler) bool {
    if (self.core.abort.isSet() or self.stopping) return false;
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

fn finish(self: *Scheduler) void {
    self.running = false;
    self.setActivityText(null);
    defer self.showActivity();
    defer self.publish();
    if (self.core.abort.isSet()) {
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

/// Ends the run and stops running key functions. The scheduler keeps running
/// until its workers are done, because they can still send to it.
fn stop(self: *Scheduler) void {
    const core = self.core;
    self.stopping = true;
    for (self.queued.items) |prompt| core.gpa.free(prompt);
    self.queued.clearRetainingCapacity();
    self.cancelDialogs();
    core.abort.set(core.io);
    if (core.caller) |caller| caller.stop(caller.ctx);
    self.interruptRun();
}

/// Sends the text of every queued prompt back and takes them off the queue.
fn returnQueued(self: *Scheduler) void {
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
fn answer(self: *Scheduler, reply: Reply, result: protocol.Response.Result) void {
    self.respond(reply, .{ .result = result });
}

fn fail(self: *Scheduler, reply: Reply, code: protocol.Response.Error.Code) void {
    self.respond(reply, .{ .err = .{ .code = code } });
}

fn failMessage(self: *Scheduler, reply: Reply, code: protocol.Response.Error.Code, message: []const u8) void {
    const text = self.core.gpa.dupe(u8, message) catch "";
    self.respond(reply, .{ .err = .{ .code = code, .message = text } });
}

fn sendSession(self: *Scheduler) void {
    const gpa = self.core.gpa;
    const id = gpa.dupe(u8, self.core.session_id) catch return;
    const cwd = gpa.dupe(u8, self.core.cwd) catch {
        gpa.free(id);
        return;
    };
    self.send(.{ .session = .{ .id = id, .cwd = cwd } });
}

fn listSessions(self: *Scheduler, reply: Reply, all: bool) void {
    if (self.ending) return self.fail(reply, .busy);
    const core = self.core;
    const root = core.sessions_root orelse return self.answer(reply, .{ .list_sessions = &.{} });
    const root_copy = core.gpa.dupe(u8, root) catch return self.fail(reply, .busy);
    const cwd_copy: ?[]u8 = if (all) null else core.gpa.dupe(u8, core.cwd) catch {
        core.gpa.free(root_copy);
        return self.fail(reply, .busy);
    };
    self.workers.concurrent(core.io, listSessionsWorker, .{ core, reply, root_copy, cwd_copy }) catch {
        core.gpa.free(root_copy);
        if (cwd_copy) |path| core.gpa.free(path);
        return self.fail(reply, .busy);
    };
    self.working += 1;
}

fn listSessionsWorker(core: *Core, reply: Reply, root: []u8, cwd: ?[]u8) void {
    defer core.gpa.free(root);
    defer if (cwd) |path| core.gpa.free(path);
    const list = sessions.list(core.gpa, core.io, root, cwd) catch |err| {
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
    const core = self.core;
    const gpa = core.gpa;
    var own_dir: ?std.Io.Dir = null;
    errdefer if (own_dir) |dir| dir.close(core.io);
    const dir: std.Io.Dir = if (core.sessions_root) |root| blk: {
        const opened = sessions.openDir(core.io, root, core.cwd) catch |err| {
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

    const id_buf = sessions.newId(core.io);
    const new_id = try gpa.dupe(u8, &id_buf);
    errdefer gpa.free(new_id);
    const new_cwd = try gpa.dupe(u8, core.cwd);
    errdefer gpa.free(new_cwd);

    const new_journal = try gpa.create(sessions.Journal);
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
    self: *Scheduler,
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
        const opened = sessions.openDirExisting(core.io, root, new_cwd) catch |err| {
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

    const new_journal = try gpa.create(sessions.Journal);
    errdefer gpa.destroy(new_journal);
    var damage: sessions.Damage = .{};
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

fn newSession(self: *Scheduler, reply: Reply) void {
    const core = self.core;
    if (!self.canSwitchSession()) return self.fail(reply, .busy);

    if (core.session_file == null and core.session_dir == null) {
        var random_bytes: [16]u8 = undefined;
        core.io.random(&random_bytes);
        core.affinity = std.fmt.bytesToHex(random_bytes, .lower);
        // ziglint-ignore: Z026
        if (core.on_session) |hook| hook.changed(hook.ctx, "", core.cwd, null) catch {};
        self.resetSession(&.{}, null, 0, .{}, null);
        self.finishSessionSwitch(null, null);
        return self.answer(reply, .new_session);
    }

    var err_buf: [192]u8 = undefined;
    var err_msg: []const u8 = "out of memory";
    var prepared = self.prepareNewSession(&err_buf, &err_msg) catch {
        return self.failMessage(reply, .session_failed, err_msg);
    };
    if (core.on_session) |hook| {
        hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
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
    self.finishSessionSwitch(null, null);
    self.answer(reply, .new_session);
}

fn switchSession(self: *Scheduler, reply: Reply, id: []const u8, target_cwd: []const u8) void {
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
    if (core.on_session) |hook| {
        hook.changed(hook.ctx, prepared.id, prepared.cwd, prepared.spill.path) catch |err| {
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

    var unknown_model: ?[]const u8 = null;
    defer if (unknown_model) |name| gpa.free(name);
    var new_selection: ?Core.Selection = null;
    if (loaded.selection) |saved| {
        defer gpa.free(saved.model);
        core.status_lock.lockUncancelable(core.io);
        defer core.status_lock.unlock(core.io);
        const usable_index: ?usize = if (models.indexOf(core.models, saved.model)) |index|
            if (core.usable(&core.models[index])) index else null
        else
            null;
        if (usable_index) |index| {
            core.wanted_level = saved.level;
            const picked: Core.Selection = .{
                .model = @intCast(index),
                .level = models.clamp(&core.models[index], saved.level),
                .wanted = saved.level,
            };
            core.selection.store(picked.pack(), .release);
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
    const core = self.core;
    const gpa = core.gpa;
    if (core.session_file) |old| old.close();
    core.releaseOwnSession();
    core.own_journal = prepared.journal;
    core.session_file = prepared.journal;
    core.own_session_dir = prepared.own_dir;
    core.session_dir = prepared.dir;
    core.own_spill = prepared.spill;
    core.spill = prepared.spill;
    gpa.free(core.session_id);
    core.session_id = prepared.id;
    gpa.free(core.cwd);
    core.cwd = prepared.cwd;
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
    const core = self.core;
    const gpa = core.gpa;
    const root = self.agents.root().session.?;
    for (root.history.items) |message| message.deinit(gpa);
    root.history.deinit(gpa);
    root.history = .fromOwnedSlice(history);
    root.journal = journal;
    root.journaled = null;
    root.context_tokens = context_tokens;
    root.seen.deinit();
    root.seen = .init(gpa, core.cwd);
    root.problem.clearRetainingCapacity();
    core.resetUsage(used, last_request);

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

fn finishSessionSwitch(self: *Scheduler, selection_changed: ?Core.Selection, unknown_model: ?[]const u8) void {
    self.sendSession();
    if (selection_changed) |picked| self.announce(picked);
    self.replay();
    if (self.core.usageReport()) |report| self.send(.{ .usage = report });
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
fn respond(self: *Scheduler, reply: Reply, outcome: protocol.Response.Outcome) void {
    const message: protocol.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
    if (self.isAttached(reply.to)) return self.send(message);
    if (!reply.to.send(message)) message.deinit(self.core.gpa);
}

/// Sends a message to the attached UI, or to the UI whose attach is not
/// done. Without them, keeps recent notices and returned prompts for the
/// next UI and drops other messages.
fn send(self: *Scheduler, message: protocol.Message) void {
    if (self.ui) |outbox| return outbox.put(message, self.budget);
    if (self.pending) |pending| return pending.outbox.put(message, self.budget);
    switch (message) {
        .notice => |notice| self.keepUnseen(notice),
        .prompts_returned => |returned| self.keepReturned(returned.text),
        else => message.deinit(self.core.gpa),
    }
}

/// Keeps returned prompts, which it owns, for the next UI.
fn keepReturned(self: *Scheduler, text: []const u8) void {
    const gpa = self.core.gpa;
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
        if (self.unseen.append(self.core.gpa, notice)) return else |_| {}
    }
    self.core.gpa.free(notice.text);
}

fn sendNotice(self: *Scheduler, kind: Notice.Kind, text: []const u8) void {
    const copy = self.core.gpa.dupe(u8, text) catch return;
    self.send(.{ .notice = .{ .kind = kind, .text = copy } });
}

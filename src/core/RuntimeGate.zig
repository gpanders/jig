//! Reference-counted shutdown gate bridging `tools.Runtime` to `Core`.
//! Closes before `Core` tears down so retained handles from background tasks
//! return safely instead of dereferencing a freed `Core`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const RefCounted = @import("../base/ref_counted.zig").RefCounted;
const dialogs = @import("../protocol/dialog.zig");
const protocol = @import("../protocol/protocol.zig");
const Notice = protocol.Notice;
const ui_status = @import("../protocol/status.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const Journal = @import("../session/Journal.zig");
const tools = @import("../tools/tools.zig");
const Core = @import("core.zig").Core;
const Session = @import("Session.zig");

const RuntimeGate = @This();

const State = struct {
    core: ?*Core,
    active: u32 = 0,
};

rc: RefCounted = .init(1),
state: Locked(State),
gpa: Allocator,
io: Io,

pub fn init(gpa: Allocator, io: Io, core: *Core) Allocator.Error!*RuntimeGate {
    const self = try gpa.create(RuntimeGate);
    self.* = .{
        .state = .init(.{ .core = core }),
        .gpa = gpa,
        .io = io,
    };
    return self;
}

/// Returns a `tools.Runtime` scoped to `agent_id` that borrows `Core`'s reference.
pub fn runtime(self: *RuntimeGate, agent_id: []const u8) tools.Runtime {
    return .{
        .ptr = self,
        .agent_id = agent_id,
        .vtable = &vtable,
    };
}

/// Acquires an active call guard on `Core`. Returns null once closed.
pub fn enter(self: *RuntimeGate) ?*Core {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const core = guard.value.core orelse return null;
    guard.value.active += 1;
    return core;
}

/// Releases one active call guard acquired by `enter`.
pub fn leave(self: *RuntimeGate) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    std.debug.assert(guard.value.active > 0);
    guard.value.active -= 1;
    if (guard.value.active == 0) guard.broadcast(self.io);
}

/// Stops accepting new calls through this gate and marks it stale.
pub fn beginClose(self: *RuntimeGate) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.core = null;
    self.rc.markStale();
}

/// Whether the gate accepts no new calls.
pub fn isClosed(self: *RuntimeGate) bool {
    return self.state.load(self.io).core == null;
}

/// Waits until every in-flight call guarded by `enter` has called `leave`.
pub fn waitIdle(self: *RuntimeGate) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    while (guard.value.active > 0) {
        guard.waitUncancelable(self.io);
    }
}

/// Closes the gate and waits until all in-flight calls drain.
pub fn close(self: *RuntimeGate) void {
    self.beginClose();
    self.waitIdle();
}

pub fn retain(self: *RuntimeGate) void {
    self.rc.retain();
}

pub fn release(self: *RuntimeGate) void {
    if (self.rc.release()) {
        self.rc.assertUnreferenced();
        std.debug.assert(self.state.inner.active == 0);
        std.debug.assert(self.state.inner.core == null);
        const gpa = self.gpa;
        self.* = undefined;
        gpa.destroy(self);
    }
}

const vtable: tools.Runtime.VTable = .{
    .retain = retainFn,
    .release = releaseFn,
    .display = displayFn,
    .notify = notifyFn,
    .notify_bundle = notifyBundleFn,
    .model_text = modelTextFn,
    .model_transcribe = modelTranscribeFn,
    .model_classify = modelClassifyFn,
    .model_list = modelListFn,
    .agents_list = agentsListFn,
    .agents_defs = agentsDefsFn,
    .read_history = readHistoryFn,
    .read_subtree_history = readSubtreeHistoryFn,
    .fill_usage = fillUsageFn,
    .list_jobs = listJobsFn,
    .get_job = getJobFn,
    .send = sendFn,
    .surfaces_set = surfacesSetFn,
    .surfaces_get = surfacesGetFn,
    .surfaces_list = surfacesListFn,
    .dialog_open = dialogOpenFn,
    .dialog_wait = dialogWaitFn,
    .dialog_close = dialogCloseFn,
    .store_get = storeGetFn,
    .store_set = storeSetFn,
    .store_delete = storeDeleteFn,
    .store_keys = storeKeysFn,
    .store_clear = storeClearFn,
    .spawn_agent = spawnAgentFn,
    .send_agent_message = sendAgentMessageFn,
    .interrupt_agent = interruptAgentFn,
    .wait_agent = waitAgentFn,
    .acquire_jobs = acquireJobsFn,
};

fn retainFn(ptr: *anyopaque) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    self.retain();
}

fn releaseFn(ptr: *anyopaque) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    self.release();
}

fn displayFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    item: tools.Display.Item,
) anyerror!void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return Session.emitDisplayFor(core, agent_id, item);
}

fn notifyFn(ptr: *anyopaque, agent_id: []const u8, level: tools.Notify.Level, text: []const u8) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return;
    defer self.leave();
    core.postNotice(agent_id, noticeKind(level), text);
}

fn notifyBundleFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    level: tools.Notify.Level,
    content_bundle: tools.content.Bundle,
    alert: ?tools.Notify.Alert,
) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return;
    defer self.leave();
    core.postNoticeBundle(agent_id, noticeKind(level), content_bundle, alert);
}

fn modelTextFn(
    ptr: *anyopaque,
    arena: Allocator,
    req: provider.ChatRequest,
) provider.ChatOutcome {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return .{ .err = "model calls are not available here" };
    defer self.leave();
    return core.chat(arena, req);
}

fn modelTranscribeFn(
    ptr: *anyopaque,
    arena: Allocator,
    req: provider.TranscribeRequest,
) provider.TranscribeOutcome {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return .{ .err = "transcription is not available here" };
    defer self.leave();
    return core.transcribe(arena, req);
}

fn modelClassifyFn(
    ptr: *anyopaque,
    arena: Allocator,
    req: provider.ClassifyRequest,
) provider.ClassifyOutcome {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return .{ .err = "classification is not available here" };
    defer self.leave();
    return core.classify(arena, req);
}

fn modelListFn(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const models.Info {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return &.{};
    defer self.leave();
    return core.listModels(arena);
}

fn agentsListFn(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const tools.lua.AgentSummary {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return &.{};
    defer self.leave();
    return core.listAgents(arena);
}

fn agentsDefsFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    arena: Allocator,
) Allocator.Error![]const tools.lua.AgentDefInfo {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return &.{};
    defer self.leave();
    return core.listAgentDefinitions(arena, agent_id);
}

fn readHistoryFn(
    ptr: *anyopaque,
    target_agent: ?[]const u8,
    arena: Allocator,
    query: Journal.HistoryQuery,
) tools.lua.HistoryError!?Journal.HistoryPage {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    defer self.leave();
    return core.readAgentHistoryQuery(arena, target_agent, query);
}

fn readSubtreeHistoryFn(
    ptr: *anyopaque,
    target_agent: ?[]const u8,
    arena: Allocator,
    query: Journal.HistoryQuery,
    abort: ?*const Latch,
) tools.lua.HistoryError!?Journal.HistoryPage {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    defer self.leave();
    return core.readSubtreeHistory(arena, target_agent, query, abort, null);
}

fn fillUsageFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    target_agent: ?[]const u8,
    arena: Allocator,
    status: *ui_status.Status,
    agent_only: bool,
) Allocator.Error!bool {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return false;
    defer self.leave();
    const target: ?[]const u8 = target_agent orelse if (agent_id.len > 0) agent_id else null;
    return core.fillUsageFor(arena, target, status, agent_only);
}

fn listJobsFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    target_agent: ?[]const u8,
    include_children: bool,
    arena: Allocator,
) Allocator.Error!?[]const tools.Jobs.Summary {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    defer self.leave();
    const target: ?[]const u8 = target_agent orelse if (agent_id.len > 0) agent_id else null;
    return core.listJobs(arena, target, include_children);
}

fn getJobFn(
    ptr: *anyopaque,
    id: u32,
    arena: Allocator,
) Allocator.Error!?tools.Jobs.Inspect {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    defer self.leave();
    return core.getJob(arena, id);
}

fn sendFn(ptr: *anyopaque, agent_id: []const u8, arena: Allocator, post: *const tools.lua.Post) tools.Result {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return tools.plainResult(arena, "not sent: runtime unavailable", true);
    defer self.leave();
    const caller: []const u8 = if (agent_id.len > 0) agent_id else core.id;
    const payload: Core.Sending.Payload = .{
        .name = post.name,
        .text = post.text,
        .data = post.data,
        .visibility = post.visibility,
        .wake = post.delivery != .@"defer",
        .origin = .agent,
    };
    const interrupt = post.delivery == .interrupt;
    return core.sendPayloadFrom(arena, caller, post.to, payload, interrupt, !interrupt);
}

fn surfacesSetFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    id: []const u8,
    spec: ?tools.Runtime.SurfaceSpec,
) anyerror!void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    if (spec) |s| {
        try core.setSurface(.{
            .id = id,
            .agent = agent_id,
            .title = s.title,
            .parts = s.parts,
            .data = s.data,
            .actions = s.actions,
            .persist = s.persist,
            .open = s.open,
        });
    } else {
        _ = try core.removeSurface(id);
    }
}

fn surfacesGetFn(ptr: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Runtime.Surface {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    defer self.leave();
    return core.getSurface(arena, id);
}

fn surfacesListFn(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const tools.Runtime.Surface {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return &.{};
    defer self.leave();
    return core.listSurfaces(arena);
}

fn dialogOpenFn(ptr: *anyopaque, agent_id: []const u8, dialog: dialogs.Dialog) Allocator.Error!u32 {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return 0;
    defer self.leave();
    var scoped = dialog;
    if (scoped.agent.len == 0) scoped.agent = agent_id;
    return core.openToolDialog(scoped);
}

fn dialogWaitFn(
    ptr: *anyopaque,
    arena: Allocator,
    id: u32,
    abort: *const Latch,
    deadline: ?Io.Timestamp,
    restart: ?*tools.Context.RestartPoint,
) Allocator.Error!dialogs.Answer {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return .cancel;
    defer self.leave();
    return core.waitToolDialog(arena, id, abort, deadline, restart);
}

fn dialogCloseFn(ptr: *anyopaque, id: u32) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return;
    defer self.leave();
    core.closeToolDialog(id);
}

fn storeGetFn(ptr: *anyopaque, arena: Allocator, key: []const u8) tools.Runtime.StoreReadError!?[]const u8 {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return core.store.get(arena, key);
}

fn storeSetFn(ptr: *anyopaque, key: []const u8, value_json: []const u8) tools.Runtime.StoreError!void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return core.store.set(key, value_json);
}

fn storeDeleteFn(ptr: *anyopaque, key: []const u8) tools.Runtime.StoreError!bool {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return core.store.delete(key);
}

fn storeKeysFn(ptr: *anyopaque, arena: Allocator, prefix: ?[]const u8) tools.Runtime.StoreReadError![]const []const u8 {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return core.store.keys(arena, prefix);
}

fn storeClearFn(ptr: *anyopaque) tools.Runtime.StoreError!void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    return core.store.clear();
}

fn spawnAgentFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    env: tools.Env,
    call: tools.Call,
    arena: Allocator,
    req: tools.agent.SpawnRequest,
) tools.Result {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return tools.plainResult(arena, "child agents cannot run here", true);
    defer self.leave();
    return core.spawnAgent(agent_id, env, call, arena, req);
}

fn sendAgentMessageFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    env: tools.Env,
    call: tools.Call,
    arena: Allocator,
    to: []const []const u8,
    text: []const u8,
    interrupt: bool,
) tools.Result {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    defer self.leave();
    return core.sendAgentMessage(agent_id, env, call, arena, to, text, interrupt);
}

fn interruptAgentFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    arena: Allocator,
    target: []const u8,
) tools.Result {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return tools.plainResult(arena, "agents cannot be interrupted here", true);
    defer self.leave();
    const caller = if (agent_id.len > 0) agent_id else core.id;
    return core.interruptFrom(arena, caller, target, null);
}

fn waitAgentFn(
    ptr: *anyopaque,
    agent_id: []const u8,
    call: tools.Call,
    arena: Allocator,
    target: []const u8,
) tools.agent.WaitResult {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse
        return .{ .result = tools.plainResult(arena, "agents cannot be waited on here", true) };
    defer self.leave();
    const caller = if (agent_id.len > 0) agent_id else core.id;
    const job = call.job_id orelse 0;
    return core.waitAgent(arena, caller, target, job, call.abort, call.restart);
}

fn acquireJobsFn(ptr: *anyopaque) ?tools.Runtime.JobsLease {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return null;
    return .{
        .jobs = core.jobs,
        .ctx = self,
        .release_fn = releaseJobsLease,
    };
}

fn releaseJobsLease(ptr: *anyopaque) void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    self.leave();
}

fn noticeKind(level: tools.Notify.Level) Notice.Kind {
    return switch (level) {
        .info => .info,
        .warning => .warning,
        .err => .err,
    };
}

const testing = std.testing;

test "RuntimeGate.waitIdle blocks until in-flight enter calls leave" {
    const io = testing.io;
    var dummy_core: Core = undefined;
    const gate = try RuntimeGate.init(testing.allocator, io, &dummy_core);
    defer gate.release();

    const entered_core = gate.enter();
    try testing.expectEqual(&dummy_core, entered_core.?);

    var waiting: Io.Event = .unset;
    var finished: Io.Event = .unset;
    const Closer = struct {
        fn run(g: *RuntimeGate, w: *Io.Event, f: *Io.Event, run_io: Io) void {
            g.beginClose();
            w.set(run_io);
            g.waitIdle();
            f.set(run_io);
        }
    };
    var closer = try io.concurrent(Closer.run, .{ gate, &waiting, &finished, io });
    waiting.waitUncancelable(io);
    try testing.expectEqual(@as(?*Core, null), gate.enter());
    try testing.expect(!finished.isSet());

    gate.leave();
    closer.await(io);
    try testing.expect(finished.isSet());
}

//! Ref-counted, agent-scoped runtime capability passed to tools for
//! core-lifetime operations without coupling `tools` to `Core`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const content = @import("../protocol/content.zig");
const dialogs = @import("../protocol/dialog.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const Journal = @import("../session/Journal.zig");
const Store = @import("../session/Store.zig");
const agent = @import("agent.zig");
const lua = @import("lua.zig");
const tool_mod = @import("tools.zig");

const Runtime = @This();

pub const StoreError = Store.SetError || error{Unavailable};
pub const StoreReadError = Allocator.Error || error{Unavailable};

/// Surface payload passed to `Runtime.surfacesSet`.
pub const SurfaceSpec = struct {
    title: []const u8 = "",
    parts: content.Body = &.{},
    data: []const u8 = "",
    actions: []const []const u8 = &.{},
    persist: bool = false,
    open: bool = false,
};

/// One active UI view of a surface, tagged with the attached UI name.
pub const SurfaceViewer = struct {
    ui: []const u8 = "",
    cols: ?u32 = null,
    rows: ?u32 = null,
    width: ?u32 = null,
    height: ?u32 = null,

    pub fn deinit(self: SurfaceViewer, gpa: Allocator) void {
        if (self.ui.len > 0) gpa.free(self.ui);
    }

    pub fn deinitSlice(gpa: Allocator, views: []const SurfaceViewer) void {
        for (views) |view| view.deinit(gpa);
        if (views.len > 0) gpa.free(views);
    }
};

/// Surface snapshot with its currently active UI views.
pub const Surface = struct {
    surface: protocol.Surface,
    views: []const SurfaceViewer = &.{},

    pub fn deinit(self: Surface, gpa: Allocator) void {
        self.surface.deinit(gpa);
        SurfaceViewer.deinitSlice(gpa, self.views);
    }
};

var noop_state: u8 = 0;
const noop_vtable: VTable = .{};

ptr: *anyopaque = @ptrCast(&noop_state),
agent_id: []const u8 = "",
vtable: *const VTable = &noop_vtable,
tools: ?tool_mod.Tools = null,
direct_jobs: ?*tool_mod.Jobs = null,

pub const VTable = struct {
    retain: *const fn (ptr: *anyopaque) void = noopRetain,
    release: *const fn (ptr: *anyopaque) void = noopRelease,
    display: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        item: tool_mod.Display.Item,
    ) anyerror!void = null,
    notify: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        level: tool_mod.Notify.Level,
        text: []const u8,
    ) void = null,
    notify_bundle: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        level: tool_mod.Notify.Level,
        content_bundle: content.Bundle,
        alert: ?tool_mod.Notify.Alert,
    ) void = null,
    model_text: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        req: provider.ChatRequest,
    ) provider.ChatOutcome = null,
    model_transcribe: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        req: provider.TranscribeRequest,
    ) provider.TranscribeOutcome = null,
    model_classify: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        req: provider.ClassifyRequest,
    ) provider.ClassifyOutcome = null,
    model_list: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
    ) Allocator.Error![]const models.Info = null,
    agents_list: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
    ) Allocator.Error![]const lua.AgentSummary = null,
    agents_defs: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        arena: Allocator,
    ) Allocator.Error![]const lua.AgentDefInfo = null,
    read_history: ?*const fn (
        ptr: *anyopaque,
        target_agent: ?[]const u8,
        arena: Allocator,
        query: Journal.HistoryQuery,
    ) lua.HistoryError!?Journal.HistoryPage = null,
    read_subtree_history: ?*const fn (
        ptr: *anyopaque,
        target_agent: ?[]const u8,
        arena: Allocator,
        query: Journal.HistoryQuery,
        abort: ?*const Latch,
    ) lua.HistoryError!?Journal.HistoryPage = null,
    fill_usage: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        target_agent: ?[]const u8,
        arena: Allocator,
        status: *ui_status.Status,
        agent_only: bool,
    ) Allocator.Error!bool = null,
    list_jobs: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        target_agent: ?[]const u8,
        include_children: bool,
        arena: Allocator,
    ) Allocator.Error!?[]const tool_mod.Jobs.Summary = null,
    get_job: ?*const fn (
        ptr: *anyopaque,
        id: u32,
        arena: Allocator,
    ) Allocator.Error!?tool_mod.Jobs.Inspect = null,
    send: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        arena: Allocator,
        post: *const lua.Post,
    ) tool_mod.Result = null,
    surfaces_set: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        id: []const u8,
        spec: ?SurfaceSpec,
    ) anyerror!void = null,
    surfaces_get: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        id: []const u8,
    ) Allocator.Error!?Surface = null,
    surfaces_list: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
    ) Allocator.Error![]const Surface = null,
    dialog_open: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        dialog: dialogs.Dialog,
    ) Allocator.Error!u32 = null,
    dialog_wait: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        id: u32,
        abort: *const Latch,
        deadline: ?std.Io.Timestamp,
        restart: ?*tool_mod.Context.RestartPoint,
    ) Allocator.Error!dialogs.Answer = null,
    dialog_close: ?*const fn (
        ptr: *anyopaque,
        id: u32,
    ) void = null,
    store_get: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        key: []const u8,
    ) StoreReadError!?[]const u8 = null,
    store_set: ?*const fn (
        ptr: *anyopaque,
        key: []const u8,
        value_json: []const u8,
    ) StoreError!void = null,
    store_delete: ?*const fn (
        ptr: *anyopaque,
        key: []const u8,
    ) StoreError!bool = null,
    store_keys: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        prefix: ?[]const u8,
    ) StoreReadError![]const []const u8 = null,
    store_clear: ?*const fn (
        ptr: *anyopaque,
    ) StoreError!void = null,
    spawn_agent: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        env: tool_mod.Env,
        call: tool_mod.Call,
        arena: Allocator,
        req: agent.SpawnRequest,
    ) tool_mod.Result = null,
    send_agent_message: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        env: tool_mod.Env,
        call: tool_mod.Call,
        arena: Allocator,
        to: []const []const u8,
        text: []const u8,
        interrupt: bool,
    ) tool_mod.Result = null,
    interrupt_agent: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        arena: Allocator,
        target: []const u8,
    ) tool_mod.Result = null,
    wait_agent: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        call: tool_mod.Call,
        arena: Allocator,
        target: []const u8,
    ) agent.WaitResult = null,
    acquire_jobs: ?*const fn (ptr: *anyopaque) ?JobsLease = null,
};

/// Scoped lease on the backing `Jobs` pool. Call `release` before the
/// owning scope returns so `Core.stop` can drain in-flight job access.
pub const JobsLease = struct {
    jobs: *tool_mod.Jobs,
    ctx: ?*anyopaque = null,
    release_fn: ?*const fn (*anyopaque) void = null,

    pub fn release(self: JobsLease) void {
        if (self.release_fn) |func| func(self.ctx.?);
    }
};

fn noopRetain(_: *anyopaque) void {}
fn noopRelease(_: *anyopaque) void {}

/// Retains a reference to the backing runtime and copies `agent_id` and any
/// `tools` policy into `arena`. Pair every successful `retain` with `release`.
pub fn retain(self: Runtime, arena: Allocator) Allocator.Error!Runtime {
    var out: Runtime = undefined;
    var retained = false;
    errdefer if (retained) self.vtable.release(self.ptr);
    inline for (@typeInfo(Runtime).@"struct".field_names) |name| {
        switch (@field(std.meta.FieldEnum(Runtime), name)) {
            .ptr => out.ptr = self.ptr,
            .vtable => out.vtable = self.vtable,
            .agent_id => out.agent_id = if (self.agent_id.len > 0) try arena.dupe(u8, self.agent_id) else "",
            .tools => out.tools = if (self.tools) |given| try given.dupe(arena) else null,
            .direct_jobs => out.direct_jobs = self.direct_jobs,
        }
    }
    self.vtable.retain(self.ptr);
    retained = true;
    return out;
}

/// Releases one retained reference to the backing runtime.
pub fn release(self: Runtime) void {
    self.vtable.release(self.ptr);
}

/// Returns a copy of this runtime with `next` as its tool registry handle.
pub fn withTools(self: Runtime, next: ?tool_mod.Tools) Runtime {
    var copy = self;
    copy.tools = next;
    return copy;
}

/// Returns a copy of this runtime with `jobs_ptr` as its direct jobs handle for tests.
pub fn withJobs(self: Runtime, jobs_ptr: ?*tool_mod.Jobs) Runtime {
    var copy = self;
    copy.direct_jobs = jobs_ptr;
    return copy;
}

/// Acquires a scoped lease on the background jobs manager when available and open.
pub fn acquireJobs(self: Runtime) ?JobsLease {
    if (self.vtable.acquire_jobs) |func| return func(self.ptr);
    if (self.direct_jobs) |jobs_ptr| return .{ .jobs = jobs_ptr };
    return null;
}

/// Reports whether a background jobs manager is currently available.
pub fn hasJobs(self: Runtime) bool {
    if (self.acquireJobs()) |lease| {
        lease.release();
        return true;
    }
    return false;
}

/// Emits a user-facing display or surface update on the calling agent.
pub fn display(
    self: Runtime,
    item: tool_mod.Display.Item,
) anyerror!void {
    const func = self.vtable.display orelse return error.Unavailable;
    return func(self.ptr, self.agent_id, item);
}

/// Sends a plain notification to the calling agent.
pub fn notify(self: Runtime, level: tool_mod.Notify.Level, text: []const u8) void {
    const func = self.vtable.notify orelse return;
    func(self.ptr, self.agent_id, level, text);
}

/// Sends a MIME-bundled notification to the calling agent.
pub fn notifyBundle(
    self: Runtime,
    level: tool_mod.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tool_mod.Notify.Alert,
) void {
    if (self.vtable.notify_bundle) |func| {
        func(self.ptr, self.agent_id, level, content_bundle, alert);
    } else {
        const text = if (content_bundle.entries.len > 0)
            content_bundle.plainText()
        else if (alert) |a|
            a.body
        else
            "";
        self.notify(level, text);
    }
}

pub fn hasModelText(self: Runtime) bool {
    return self.vtable.model_text != null;
}

pub fn modelText(self: Runtime, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
    const func = self.vtable.model_text orelse return .{ .err = "model calls are not available here" };
    return func(self.ptr, arena, req);
}

pub fn hasModelTranscribe(self: Runtime) bool {
    return self.vtable.model_transcribe != null;
}

pub fn hasModelClassify(self: Runtime) bool {
    return self.vtable.model_classify != null;
}

pub fn modelTranscribe(
    self: Runtime,
    arena: Allocator,
    req: provider.TranscribeRequest,
) provider.TranscribeOutcome {
    const func = self.vtable.model_transcribe orelse return .{ .err = "transcription is not available here" };
    return func(self.ptr, arena, req);
}

pub fn modelClassify(
    self: Runtime,
    arena: Allocator,
    req: provider.ClassifyRequest,
) provider.ClassifyOutcome {
    const func = self.vtable.model_classify orelse return .{ .err = "classification is not available here" };
    return func(self.ptr, arena, req);
}

pub fn modelList(self: Runtime, arena: Allocator) Allocator.Error![]const models.Info {
    const func = self.vtable.model_list orelse return &.{};
    return func(self.ptr, arena);
}

pub fn agentsList(self: Runtime, arena: Allocator) Allocator.Error![]const lua.AgentSummary {
    const func = self.vtable.agents_list orelse return &.{};
    return func(self.ptr, arena);
}

pub fn agentsDefs(self: Runtime, arena: Allocator) Allocator.Error![]const lua.AgentDefInfo {
    const func = self.vtable.agents_defs orelse return &.{};
    return func(self.ptr, self.agent_id, arena);
}

pub fn hasReadHistory(self: Runtime) bool {
    return self.vtable.read_history != null;
}

pub fn hasReadSubtreeHistory(self: Runtime) bool {
    return self.vtable.read_subtree_history != null;
}

pub fn readHistory(
    self: Runtime,
    arena: Allocator,
    target_agent: ?[]const u8,
    query: Journal.HistoryQuery,
) lua.HistoryError!?Journal.HistoryPage {
    const func = self.vtable.read_history orelse return null;
    return func(self.ptr, target_agent, arena, query);
}

pub fn readSubtreeHistory(
    self: Runtime,
    arena: Allocator,
    target_agent: ?[]const u8,
    query: Journal.HistoryQuery,
    abort: ?*const Latch,
) lua.HistoryError!?Journal.HistoryPage {
    const func = self.vtable.read_subtree_history orelse return null;
    return func(self.ptr, target_agent, arena, query, abort);
}

pub fn hasFillUsage(self: Runtime) bool {
    return self.vtable.fill_usage != null;
}

pub fn fillUsage(
    self: Runtime,
    arena: Allocator,
    target_agent: ?[]const u8,
    status: *ui_status.Status,
    agent_only: bool,
) Allocator.Error!bool {
    const func = self.vtable.fill_usage orelse return false;
    return func(self.ptr, self.agent_id, target_agent, arena, status, agent_only);
}

pub fn hasJobsApi(self: Runtime) bool {
    return self.vtable.list_jobs != null or self.direct_jobs != null;
}

pub fn listJobs(
    self: Runtime,
    arena: Allocator,
    target_agent: ?[]const u8,
    include_children: bool,
) Allocator.Error!?[]const tool_mod.Jobs.Summary {
    if (self.vtable.list_jobs) |func| {
        return func(self.ptr, self.agent_id, target_agent, include_children, arena);
    }
    const jobs_ptr = self.direct_jobs orelse return null;
    const owner = target_agent orelse self.agent_id;
    if (owner.len == 0) return null;
    if (target_agent) |requested| {
        if (!protocol.matchesAgentId(self.agent_id, requested)) return null;
    }
    return try jobs_ptr.list(arena, self.agent_id);
}

pub fn getJob(
    self: Runtime,
    arena: Allocator,
    id: u32,
) Allocator.Error!?tool_mod.Jobs.Inspect {
    if (self.vtable.get_job) |func| {
        return func(self.ptr, id, arena);
    }
    const jobs_ptr = self.direct_jobs orelse return null;
    return jobs_ptr.inspectById(arena, id);
}

pub fn hasSend(self: Runtime) bool {
    return self.vtable.send != null;
}

pub fn send(self: Runtime, arena: Allocator, post: *const lua.Post) tool_mod.Result {
    const func = self.vtable.send orelse return tool_mod.plainResult(arena, "not sent: unavailable", true);
    return func(self.ptr, self.agent_id, arena, post);
}

pub fn surfacesSet(self: Runtime, id: []const u8, spec: ?SurfaceSpec) anyerror!void {
    const func = self.vtable.surfaces_set orelse return error.Unavailable;
    return func(self.ptr, self.agent_id, id, spec);
}

pub fn surfacesGet(self: Runtime, arena: Allocator, id: []const u8) Allocator.Error!?Surface {
    const func = self.vtable.surfaces_get orelse return null;
    return func(self.ptr, arena, id);
}

pub fn surfacesList(self: Runtime, arena: Allocator) Allocator.Error![]const Surface {
    const func = self.vtable.surfaces_list orelse return &.{};
    return func(self.ptr, arena);
}

pub fn dialogOpen(self: Runtime, dialog: dialogs.Dialog) Allocator.Error!u32 {
    const func = self.vtable.dialog_open orelse return 0;
    return func(self.ptr, self.agent_id, dialog);
}

pub fn dialogWait(
    self: Runtime,
    arena: Allocator,
    id: u32,
    abort: *const Latch,
    deadline: ?std.Io.Timestamp,
    restart: ?*tool_mod.Context.RestartPoint,
) Allocator.Error!dialogs.Answer {
    const func = self.vtable.dialog_wait orelse return .cancel;
    return func(self.ptr, arena, id, abort, deadline, restart);
}

pub fn dialogClose(self: Runtime, id: u32) void {
    const func = self.vtable.dialog_close orelse return;
    func(self.ptr, id);
}

pub fn storeGet(self: Runtime, arena: Allocator, key: []const u8) StoreReadError!?[]const u8 {
    const func = self.vtable.store_get orelse return error.Unavailable;
    return func(self.ptr, arena, key);
}

pub fn storeSet(self: Runtime, key: []const u8, value_json: []const u8) StoreError!void {
    const func = self.vtable.store_set orelse return error.Unavailable;
    return func(self.ptr, key, value_json);
}

pub fn storeDelete(self: Runtime, key: []const u8) StoreError!bool {
    const func = self.vtable.store_delete orelse return error.Unavailable;
    return func(self.ptr, key);
}

pub fn storeKeys(self: Runtime, arena: Allocator, prefix: ?[]const u8) StoreReadError![]const []const u8 {
    const func = self.vtable.store_keys orelse return error.Unavailable;
    return func(self.ptr, arena, prefix);
}

pub fn storeClear(self: Runtime) StoreError!void {
    const func = self.vtable.store_clear orelse return error.Unavailable;
    return func(self.ptr);
}

/// Starts a child agent on the calling agent's runtime.
pub fn spawnAgent(
    self: Runtime,
    env: tool_mod.Env,
    call: tool_mod.Call,
    arena: Allocator,
    req: agent.SpawnRequest,
) tool_mod.Result {
    const func = self.vtable.spawn_agent orelse
        return tool_mod.plainResult(arena, "child agents cannot run here", true);
    return func(self.ptr, self.agent_id, env, call, arena, req);
}

/// Sends a message to one or more agents on the calling agent's runtime.
pub fn sendAgentMessage(
    self: Runtime,
    env: tool_mod.Env,
    call: tool_mod.Call,
    arena: Allocator,
    to: []const []const u8,
    text: []const u8,
    interrupt: bool,
) tool_mod.Result {
    const func = self.vtable.send_agent_message orelse
        return tool_mod.plainResult(arena, "messages cannot be sent here", true);
    return func(self.ptr, self.agent_id, env, call, arena, to, text, interrupt);
}

/// Ends the current turn of the agent identified by `target`.
pub fn interruptAgent(self: Runtime, arena: Allocator, target: []const u8) tool_mod.Result {
    const func = self.vtable.interrupt_agent orelse
        return tool_mod.plainResult(arena, "agents cannot be interrupted here", true);
    return func(self.ptr, self.agent_id, arena, target);
}

/// Waits until the agent identified by `target` is quiescent and returns its
/// last reply. When `call.abort` is set, stops the agent and waits for it,
/// unless jig is stopping.
pub fn waitAgent(self: Runtime, call: tool_mod.Call, arena: Allocator, target: []const u8) agent.WaitResult {
    const func = self.vtable.wait_agent orelse
        return .{ .result = tool_mod.plainResult(arena, "agents cannot be waited on here", true) };
    return func(self.ptr, self.agent_id, call, arena, target);
}

/// Adapts this runtime to a `tools.Notify` sink valid for the lifetime of `self`.
pub fn asNotify(self: *const Runtime) tool_mod.Notify {
    return .{
        .ctx = @constCast(self),
        .send = notifySendAdapter,
        .send_bundle = notifyBundleAdapter,
    };
}

/// Wraps a `tools.Notify` sink in a non-ref-counted `Runtime` for tests.
pub fn fromNotify(sink: *const tool_mod.Notify) Runtime {
    return .{
        .ptr = @constCast(sink),
        .vtable = &notify_vtable,
    };
}

/// Wraps a `Store` in a non-ref-counted `Runtime` for tests.
pub fn fromStore(store: *Store) Runtime {
    return .{
        .ptr = store,
        .vtable = &store_vtable,
    };
}

const notify_vtable: VTable = .{
    .notify = notifyForward,
    .notify_bundle = notifyBundleForward,
};

const store_vtable: VTable = .{
    .store_get = storeGetDirect,
    .store_set = storeSetDirect,
    .store_delete = storeDeleteDirect,
    .store_keys = storeKeysDirect,
    .store_clear = storeClearDirect,
};

fn storeGetDirect(ptr: *anyopaque, arena: Allocator, key: []const u8) StoreReadError!?[]const u8 {
    const store: *Store = @ptrCast(@alignCast(ptr));
    return store.get(arena, key);
}

fn storeSetDirect(ptr: *anyopaque, key: []const u8, value_json: []const u8) StoreError!void {
    const store: *Store = @ptrCast(@alignCast(ptr));
    return store.set(key, value_json);
}

fn storeDeleteDirect(ptr: *anyopaque, key: []const u8) StoreError!bool {
    const store: *Store = @ptrCast(@alignCast(ptr));
    return store.delete(key);
}

fn storeKeysDirect(ptr: *anyopaque, arena: Allocator, prefix: ?[]const u8) StoreReadError![]const []const u8 {
    const store: *Store = @ptrCast(@alignCast(ptr));
    return store.keys(arena, prefix);
}

fn storeClearDirect(ptr: *anyopaque) StoreError!void {
    const store: *Store = @ptrCast(@alignCast(ptr));
    return store.clear();
}

fn notifyForward(ptr: *anyopaque, _: []const u8, level: tool_mod.Notify.Level, text: []const u8) void {
    const sink: *const tool_mod.Notify = @ptrCast(@alignCast(ptr));
    sink.send(sink.ctx, level, text);
}

fn notifyBundleForward(
    ptr: *anyopaque,
    _: []const u8,
    level: tool_mod.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tool_mod.Notify.Alert,
) void {
    const sink: *const tool_mod.Notify = @ptrCast(@alignCast(ptr));
    sink.bundle(level, content_bundle, alert);
}

fn notifySendAdapter(ctx: *anyopaque, level: tool_mod.Notify.Level, text: []const u8) void {
    const self: *const Runtime = @ptrCast(@alignCast(ctx));
    self.notify(level, text);
}

fn notifyBundleAdapter(
    ctx: *anyopaque,
    level: tool_mod.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tool_mod.Notify.Alert,
) void {
    const self: *const Runtime = @ptrCast(@alignCast(ctx));
    self.notifyBundle(level, content_bundle, alert);
}

//! Ref-counted, agent-scoped runtime capability passed to tools for
//! core-lifetime operations without coupling `tools` to `Core`.

const std = @import("std");
const Latch = @import("../base/Latch.zig");
const content = @import("../protocol/content.zig");
const ui_status = @import("../protocol/status.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const Journal = @import("../session/Journal.zig");
const Store = @import("../session/Store.zig");
const lua = @import("lua.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

const Runtime = @This();

pub const StoreError = Store.SetError || error{Unavailable};
pub const StoreReadError = Allocator.Error || error{Unavailable};

ptr: *anyopaque,
agent_id: []const u8 = "",
vtable: *const VTable,

pub const VTable = struct {
    retain: *const fn (ptr: *anyopaque) void = noopRetain,
    release: *const fn (ptr: *anyopaque) void = noopRelease,
    display: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        metadata: tools.Context.Metadata,
        abort: *const Latch,
        item: tools.Display.Item,
    ) anyerror!void = null,
    notify: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        level: tools.Notify.Level,
        text: []const u8,
    ) void = null,
    notify_bundle: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        level: tools.Notify.Level,
        content_bundle: content.Bundle,
        alert: ?tools.Notify.Alert,
    ) void = null,
    model_text: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        req: provider.ChatRequest,
    ) provider.ChatOutcome = null,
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
        agent_id: []const u8,
        arena: Allocator,
        at: ?u32,
        context: bool,
    ) lua.HistoryError!?[]const Journal.Snapshot = null,
    fill_usage: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        arena: Allocator,
        status: *ui_status.Status,
    ) Allocator.Error!bool = null,
    send: ?*const fn (
        ptr: *anyopaque,
        agent_id: []const u8,
        arena: Allocator,
        to: []const u32,
        payload: lua.SendPayload,
        interrupt: bool,
        allow_self: bool,
    ) tools.Result = null,
    vars_get: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
        name: []const u8,
    ) Allocator.Error!?[]u8 = null,
    vars_set: ?*const fn (
        ptr: *anyopaque,
        name: []const u8,
        json: ?[]const u8,
        persist: bool,
    ) Allocator.Error!void = null,
    vars_list: ?*const fn (
        ptr: *anyopaque,
        arena: Allocator,
    ) Allocator.Error![]u8 = null,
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
};

fn noopRetain(_: *anyopaque) void {}
fn noopRelease(_: *anyopaque) void {}

/// Retains a reference to the backing runtime and copies `agent_id` into
/// `arena`. Pair every successful `retain` with `release`.
pub fn retain(self: Runtime, arena: Allocator) Allocator.Error!Runtime {
    const owned_agent: []const u8 = if (self.agent_id.len > 0) try arena.dupe(u8, self.agent_id) else "";
    self.vtable.retain(self.ptr);
    return .{
        .ptr = self.ptr,
        .agent_id = owned_agent,
        .vtable = self.vtable,
    };
}

/// Releases one retained reference to the backing runtime.
pub fn release(self: Runtime) void {
    self.vtable.release(self.ptr);
}

/// Emits a user-facing display or surface update on the calling agent.
pub fn display(
    self: Runtime,
    metadata: tools.Context.Metadata,
    abort: *const Latch,
    item: tools.Display.Item,
) anyerror!void {
    const func = self.vtable.display orelse return error.Unavailable;
    return func(self.ptr, self.agent_id, metadata, abort, item);
}

/// Sends a plain notification to the calling agent.
pub fn notify(self: Runtime, level: tools.Notify.Level, text: []const u8) void {
    const func = self.vtable.notify orelse return;
    func(self.ptr, self.agent_id, level, text);
}

/// Sends a MIME-bundled notification to the calling agent.
pub fn notifyBundle(
    self: Runtime,
    level: tools.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tools.Notify.Alert,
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

pub fn readHistory(
    self: Runtime,
    arena: Allocator,
    at: ?u32,
    context: bool,
) lua.HistoryError!?[]const Journal.Snapshot {
    const func = self.vtable.read_history orelse return null;
    return func(self.ptr, self.agent_id, arena, at, context);
}

pub fn fillUsage(self: Runtime, arena: Allocator, status: *ui_status.Status) Allocator.Error!bool {
    const func = self.vtable.fill_usage orelse return false;
    return func(self.ptr, self.agent_id, arena, status);
}

pub fn hasSend(self: Runtime) bool {
    return self.vtable.send != null;
}

pub fn send(
    self: Runtime,
    arena: Allocator,
    to: []const u32,
    payload: lua.SendPayload,
    interrupt: bool,
    allow_self: bool,
) tools.Result {
    const func = self.vtable.send orelse return tools.plainResult(arena, "not sent: unavailable", true);
    return func(self.ptr, self.agent_id, arena, to, payload, interrupt, allow_self);
}

pub fn varsGet(self: Runtime, arena: Allocator, name: []const u8) Allocator.Error!?[]u8 {
    const func = self.vtable.vars_get orelse return null;
    return func(self.ptr, arena, name);
}

pub fn varsSet(self: Runtime, name: []const u8, json: ?[]const u8, persist: bool) Allocator.Error!void {
    const func = self.vtable.vars_set orelse return;
    return func(self.ptr, name, json, persist);
}

pub fn varsList(self: Runtime, arena: Allocator) Allocator.Error![]u8 {
    const func = self.vtable.vars_list orelse return &.{};
    return func(self.ptr, arena);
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

/// Adapts this runtime to a `tools.Notify` sink valid for the lifetime of `self`.
pub fn asNotify(self: *const Runtime) tools.Notify {
    return .{
        .ctx = @constCast(self),
        .send = notifySendAdapter,
        .send_bundle = notifyBundleAdapter,
    };
}

/// Wraps a `tools.Notify` sink in a non-ref-counted `Runtime` for tests.
pub fn fromNotify(sink: *const tools.Notify) Runtime {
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

fn notifyForward(ptr: *anyopaque, _: []const u8, level: tools.Notify.Level, text: []const u8) void {
    const sink: *const tools.Notify = @ptrCast(@alignCast(ptr));
    sink.send(sink.ctx, level, text);
}

fn notifyBundleForward(
    ptr: *anyopaque,
    _: []const u8,
    level: tools.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tools.Notify.Alert,
) void {
    const sink: *const tools.Notify = @ptrCast(@alignCast(ptr));
    sink.bundle(level, content_bundle, alert);
}

fn notifySendAdapter(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
    const self: *const Runtime = @ptrCast(@alignCast(ctx));
    self.notify(level, text);
}

fn notifyBundleAdapter(
    ctx: *anyopaque,
    level: tools.Notify.Level,
    content_bundle: content.Bundle,
    alert: ?tools.Notify.Alert,
) void {
    const self: *const Runtime = @ptrCast(@alignCast(ctx));
    self.notifyBundle(level, content_bundle, alert);
}

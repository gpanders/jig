//! Ref-counted, agent-scoped runtime capability passed to tools for
//! core-lifetime operations without coupling `tools` to `Core`.

const std = @import("std");
const Latch = @import("../base/Latch.zig");
const content = @import("../protocol/content.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

const Runtime = @This();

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

const notify_vtable: VTable = .{
    .notify = notifyForward,
    .notify_bundle = notifyBundleForward,
};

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

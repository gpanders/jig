//! Reference-counted shutdown gate bridging `tools.Runtime` to `Core`.
//! Closes before `Core` tears down so retained handles from background tasks
//! return safely instead of dereferencing a freed `Core`.

const std = @import("std");
const Latch = @import("../base/Latch.zig");
const RefCounted = @import("../base/RefCounted.zig").RefCounted;
const tools = @import("../tools/tools.zig");
const Notice = @import("../protocol/protocol.zig").Notice;
const Core = @import("core.zig").Core;
const Session = @import("Session.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const RuntimeGate = @This();

rc: RefCounted = .init(1),
mutex: Io.Mutex = .init,
active: u32 = 0,
idle: Io.Event = .is_set,
core: ?*Core,
gpa: Allocator,
io: Io,

pub fn init(gpa: Allocator, io: Io, core: *Core) Allocator.Error!*RuntimeGate {
    const self = try gpa.create(RuntimeGate);
    self.* = .{
        .core = core,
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
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const core = self.core orelse return null;
    self.active += 1;
    self.idle.reset();
    return core;
}

/// Releases one active call guard acquired by `enter`.
pub fn leave(self: *RuntimeGate) void {
    self.mutex.lockUncancelable(self.io);
    std.debug.assert(self.active > 0);
    self.active -= 1;
    if (self.active == 0) self.idle.set(self.io);
    self.mutex.unlock(self.io);
}

/// Stops accepting new calls through this gate and marks it stale.
pub fn beginClose(self: *RuntimeGate) void {
    self.mutex.lockUncancelable(self.io);
    self.core = null;
    self.rc.markStale();
    self.mutex.unlock(self.io);
}

/// Waits until every in-flight call guarded by `enter` has called `leave`.
pub fn waitIdle(self: *RuntimeGate) void {
    self.mutex.lockUncancelable(self.io);
    while (self.active > 0) {
        self.mutex.unlock(self.io);
        self.idle.waitUncancelable(self.io);
        self.mutex.lockUncancelable(self.io);
    }
    self.mutex.unlock(self.io);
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
        std.debug.assert(self.active == 0);
        std.debug.assert(self.core == null);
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
    metadata: tools.Context.Metadata,
    abort: *const Latch,
    item: tools.Display.Item,
) anyerror!void {
    const self: *RuntimeGate = @ptrCast(@alignCast(ptr));
    const core = self.enter() orelse return error.Unavailable;
    defer self.leave();
    const rt = self.runtime(agent_id);
    return Session.emitDisplayFor(core, agent_id, metadata, abort, rt.asNotify(), item);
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

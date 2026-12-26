const std = @import("std");

const vaxis = @import("vaxis");

const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const Core = @import("../core/core.zig").Core;
const Vars = @import("../core/Vars.zig");
const extension = @import("../lua/extension.zig");
const agents = @import("../prompt/agents.zig");
const content = @import("../protocol/content.zig");
const ui_options = @import("../protocol/options.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const Journal = @import("../session/Journal.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");
const Registry = @import("../tools/registry.zig").Registry;
const Ui = @import("../tools/registry.zig").Ui;
const tools = @import("../tools/tools.zig");
const tui_chrome = @import("../tui/chrome.zig");
const tui_options = @import("../tui/options.zig");
const tui = @import("../tui/tui.zig");
const tui_row = @import("../tui/view/row.zig");
const Child = @import("child.zig").Child;
const streamOf = @import("child.zig").streamOf;
const flags = @import("flags.zig");
const remote = @import("remote.zig");

const SessionSlot = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *tui.Tui,
    state: Locked(State) = .init(.{}),
    id: []const u8 = "",
    cwd: []const u8 = "",
    socket: ?[]const u8 = null,
    child: *Child = undefined,

    const State = struct {
        active: bool = false,
        ended: bool = false,
        claim_parent: ?[]const u8 = null,
    };

    fn create(gpa: std.mem.Allocator, io: std.Io, ui: *tui.Tui, socket: ?[]const u8) !*SessionSlot {
        const slot = try gpa.create(SessionSlot);
        errdefer gpa.destroy(slot);
        const sock: ?[]const u8 = if (socket) |path| try gpa.dupe(u8, path) else null;
        slot.* = .{ .gpa = gpa, .io = io, .ui = ui, .socket = sock };
        return slot;
    }

    fn deinitFields(self: *SessionSlot) void {
        self.gpa.free(self.id);
        self.gpa.free(self.cwd);
        if (self.socket) |path| self.gpa.free(path);
        self.gpa.destroy(self);
    }

    fn setActive(self: *SessionSlot, active: bool) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.active = active;
    }

    fn isEnded(self: *SessionSlot) bool {
        return self.state.load(self.io).ended;
    }

    fn updateIdentity(self: *SessionSlot, session: ?protocol.Session) void {
        const s = session orelse return;
        if (s.id.len > 0 and !std.mem.eql(u8, self.id, s.id)) {
            const copy = self.gpa.dupe(u8, s.id) catch return;
            self.gpa.free(self.id);
            self.id = copy;
        }
        if (s.cwd.len > 0 and !std.mem.eql(u8, self.cwd, s.cwd)) {
            const copy = self.gpa.dupe(u8, s.cwd) catch return;
            self.gpa.free(self.cwd);
            self.cwd = copy;
        }
    }

    fn deliverySink(self: *SessionSlot) protocol.Sink(protocol.Delivery, .blocking) {
        return .{ .ctx = self, .sendFn = forwardDelivery };
    }

    fn endSink(self: *SessionSlot) protocol.Sink([]const u8, .blocking) {
        return .{ .ctx = self, .sendFn = forwardEnd };
    }

    fn forwardDelivery(ctx: *anyopaque, delivery: protocol.Delivery) bool {
        const self: *SessionSlot = @ptrCast(@alignCast(ctx));
        const message = delivery.message;
        const active, const claim_parent = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const parent = if (message == .response and
                message.response.outcome == .result and
                message.response.outcome.result == .attach) guard.value.claim_parent else null;
            if (parent != null) guard.value.claim_parent = null;
            break :blk .{ guard.value.active, parent };
        };
        if (claim_parent) |parent| {
            const sid = message.response.outcome.result.attach.snapshot.session.id;
            if (runtime.isSafeName(sid)) {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.mem.print(&buf, "{s}/{s}", .{ parent, sid })) |dir| {
                    if (runtime.readPid(self.io, dir)) |pid| self.child.claim(pid);
                } else |_| {}
            }
        }
        if (!active) {
            message.deinit(self.gpa);
            return true;
        }
        return self.ui.deliveries().send(delivery);
    }

    fn forwardEnd(ctx: *anyopaque, output: []const u8) bool {
        const self: *SessionSlot = @ptrCast(@alignCast(ctx));
        const active = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.ended = true;
            break :blk guard.value.active;
        };
        if (!active) {
            self.gpa.free(output);
            return true;
        }
        return self.ui.endSink().send(output);
    }
};

const SessionPool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *tui.Tui,
    sessions_root: ?[]const u8,
    runtime_parent: ?[]const u8,
    slots: std.ArrayList(*SessionSlot) = .empty,

    fn provider(self: *SessionPool) tui.Tui.SessionProvider {
        return .{ .ctx = self, .list = listSessions };
    }

    fn listSessions(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        all: bool,
        current_cwd: []const u8,
    ) anyerror![]session_list.Entry {
        const self: *SessionPool = @ptrCast(@alignCast(ctx));
        var known_buf: [1]session_list.Known = undefined;
        var known_len: usize = 0;
        if (self.ui.session) |session| if (session.id.len > 0) {
            known_buf[0] = .{
                .id = session.id,
                .cwd = session.cwd,
                .title = self.ui.rootTitle(),
                .state = self.ui.liveState(),
            };
            known_len = 1;
        };
        const cwd_filter: ?[]const u8 = if (all or current_cwd.len == 0) null else current_cwd;
        return session_list.list(
            gpa,
            self.io,
            self.sessions_root,
            self.runtime_parent,
            cwd_filter,
            known_buf[0..known_len],
        );
    }

    fn findAlive(self: *SessionPool, id: []const u8) ?*SessionSlot {
        for (self.slots.items) |slot| {
            if (!slot.isEnded() and std.mem.eql(u8, slot.id, id)) return slot;
        }
        return null;
    }

    fn remove(self: *SessionPool, target: *SessionSlot, disconnect_only: bool) void {
        for (self.slots.items, 0..) |slot, idx| {
            if (slot == target) {
                _ = self.slots.orderedRemove(idx);
                break;
            }
        }
        target.setActive(false);
        if (disconnect_only) target.child.disconnect() else target.child.stop();
        target.deinitFields();
    }

    fn pruneDead(self: *SessionPool, keep: ?*SessionSlot) void {
        var idx: usize = 0;
        while (idx < self.slots.items.len) {
            const slot = self.slots.items[idx];
            if (slot != keep and slot.isEnded()) {
                _ = self.slots.orderedRemove(idx);
                slot.child.stop();
                slot.deinitFields();
                continue;
            }
            idx += 1;
        }
    }

    fn adoptBackground(self: *SessionPool, own_log: ?[]const u8, saved_slot: KeptSlot) !*SessionSlot {
        if (saved_slot.fd < 3) return error.InvalidFd;
        _ = std.c.fcntl(saved_slot.fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        const slot = try SessionSlot.create(self.gpa, self.io, self.ui, saved_slot.socket);
        errdefer slot.deinitFields();
        if (saved_slot.id.len > 0) {
            slot.id = try self.gpa.dupe(u8, saved_slot.id);
        }
        if (saved_slot.cwd.len > 0) {
            slot.cwd = try self.gpa.dupe(u8, saved_slot.cwd);
        }
        slot.child = try Child.adopt(
            self.gpa,
            self.io,
            streamOf(saved_slot.fd),
            own_log,
            slot.deliverySink(),
            slot.endSink(),
        );
        if (saved_slot.pid != 0) slot.child.claim(saved_slot.pid);
        try self.slots.append(self.gpa, slot);
        return slot;
    }

    fn collectKeptSlots(
        self: *SessionPool,
        arena: std.mem.Allocator,
        active: *SessionSlot,
    ) !struct { slots: []const KeptSlot, files: []const std.Io.File } {
        self.pruneDead(active);
        var saved_slots: std.ArrayList(KeptSlot) = .empty;
        var files: std.ArrayList(std.Io.File) = .empty;
        if (active.socket == null) {
            try files.append(arena, fileOf(active.child.connection));
        }
        for (self.slots.items) |slot| {
            if (slot == active or slot.isEnded()) continue;
            const pid: u32 = if (slot.child.processId()) |id| @intCast(id) else 0;
            try saved_slots.append(arena, .{
                .fd = slot.child.connection.socket.handle,
                .pid = pid,
                .id = slot.id,
                .cwd = slot.cwd,
                .socket = slot.socket,
            });
            try files.append(arena, fileOf(slot.child.connection));
        }
        return .{ .slots = saved_slots.items, .files = files.items };
    }

    const SlotSource = union(enum) {
        adopt: struct { connection: std.Io.net.Stream, socket: ?[]const u8, claim_parent: ?[]const u8 = null },
        spawn: struct {
            argv: []const []const u8,
            cwd: std.process.Child.Cwd,
            environ: *const std.process.Environ.Map,
        },
    };

    fn openSlot(self: *SessionPool, own_log: ?[]const u8, source: SlotSource) !*SessionSlot {
        const socket = switch (source) {
            .adopt => |a| a.socket,
            .spawn => null,
        };
        const slot = try SessionSlot.create(self.gpa, self.io, self.ui, socket);
        errdefer slot.deinitFields();
        slot.setActive(true);
        switch (source) {
            .adopt => |a| {
                {
                    const guard = slot.state.lock(self.io);
                    defer guard.unlock(self.io);
                    guard.value.claim_parent = a.claim_parent;
                }
                slot.child = try Child.adopt(
                    self.gpa,
                    self.io,
                    a.connection,
                    own_log,
                    slot.deliverySink(),
                    slot.endSink(),
                );
            },
            .spawn => |s| {
                slot.child = try Child.start(
                    self.gpa,
                    self.io,
                    s.argv,
                    s.cwd,
                    s.environ,
                    own_log,
                    slot.deliverySink(),
                    slot.endSink(),
                );
            },
        }
        try self.slots.append(self.gpa, slot);
        return slot;
    }

    fn disconnectAll(self: *SessionPool) void {
        {
            self.slots.lockPointers();
            defer self.slots.unlockPointers();
            for (self.slots.items) |slot| {
                slot.setActive(false);
                slot.child.disconnect();
                slot.deinitFields();
            }
        }
        self.slots.deinit(self.gpa);
    }
};

/// The file of `stream`, which a new process inherits.
fn fileOf(stream: std.Io.net.Stream) std.Io.File {
    return .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } };
}

fn connectUnixSocket(io: std.Io, path: []const u8) ?std.Io.net.Stream {
    const attach: flags.Attach = .{ .address = .{ .unix = path }, .args = &.{} };
    return attach.connect(io) catch null;
}

fn retryUnixSocket(io: std.Io, path: []const u8, deadline: std.Io.Timestamp) ?std.Io.net.Stream {
    if (std.Io.Clock.awake.now(io).compare(.gt, deadline)) return null;
    std.Io.sleep(io, .fromMilliseconds(20), .awake) catch return null;
    return flags.Attach.connectUnixUntil(io, path, deadline) catch null;
}

pub const AttachSession = struct {
    id: []const u8,
    cwd: []const u8,
};

pub fn runUi(
    init: std.process.Init,
    ui_args: []const []const u8,
    parsed: flags.Flags,
    adopted: ?Adopted,
    attach_session: ?AttachSession,
) !Ending {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const saved = parsed.session != .none;

    logging.configureProcess(arena, io, init.environ_map, .{
        .role = "tui",
        .stderr_mode = .off,
    });
    defer logging.setStderrMode(.errors_only);

    const kept_slots = takeKeptSlots(arena, init.environ_map);

    const own_log = if (parsed.log_file == null) logPath(gpa, arena, io, init.environ_map, adopted == null) else null;
    defer if (own_log) |path| runtime.removeRoot(io, std.Io.Dir.path.dirname(path).?);
    const args = if (own_log) |path| try std.mem.concat(
        arena,
        []const u8,
        &.{ ui_args, &.{ "--log-file", path } },
    ) else ui_args;

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    const initial_id = if (attach_session) |s| s.id else "";
    var core_args = try flags.coreArgs(arena, exe, args, initial_id, null);
    var core_cwd: std.process.Child.Cwd = if (attach_session) |s|
        if (s.cwd.len > 0) .{ .path = s.cwd } else .inherit
    else
        .inherit;

    const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch null;
    const runtime_parent: ?[]const u8 = runtime.runtimeParent(arena, io, init.environ_map) catch null;

    const ui = try tui.Tui.init(gpa, io);
    defer ui.deinit();

    var pool: SessionPool = .{
        .gpa = gpa,
        .io = io,
        .ui = ui,
        .sessions_root = sessions_root,
        .runtime_parent = runtime_parent,
    };
    defer pool.disconnectAll();
    ui.sessions = pool.provider();

    try ui.open(init.environ_map);
    defer ui.close();

    const active_fd: ?std.posix.fd_t = if (adopted) |found| found.connection.socket.handle else null;
    for (kept_slots) |saved_slot| {
        if (active_fd != null and saved_slot.fd == active_fd.?) continue;
        // ziglint-ignore: Z026
        _ = pool.adoptBackground(own_log, saved_slot) catch {};
    }

    const initial_conn = adopted orelse try liveCore(arena, io, init.environ_map, parsed.session);
    var active: *SessionSlot = try pool.openSlot(own_log, if (initial_conn) |found|
        .{ .adopt = .{
            .connection = found.connection,
            .socket = found.socket,
            .claim_parent = if (found.socket == null) runtime_parent else null,
        } }
    else
        .{ .spawn = .{ .argv = core_args, .cwd = core_cwd, .environ = init.environ_map } });

    var fallback: ?*SessionSlot = null;
    var rapid = false;
    var unix_retry_deadline: ?std.Io.Timestamp = null;
    while (true) {
        const started: std.Io.Timestamp = .now(io, .awake);
        const outcome = ui.run(active.child.sink()) catch |err| switch (err) {
            error.IncompatibleCore => {
                if (fallback) |prev| if (prev != active and !prev.isEnded()) {
                    fallback = null;
                    pool.remove(active, true);
                    prev.setActive(true);
                    active = prev;
                    continue;
                };
                return .{
                    .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                    .session_cwd = try sessionCwd(arena, ui.session),
                    .failure = try stopReason(
                        arena,
                        "the core uses a different protocol version than this UI; restart jig",
                        "",
                        ui.pane.editor.slice(),
                    ),
                };
            },
            else => |other| return other,
        };
        active.updateIdentity(ui.session);
        const output = ui.end_reason orelse "";
        if (outcome != .core_failed) unix_retry_deadline = null;
        switch (outcome) {
            .quit => return .{
                .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                .session_cwd = try sessionCwd(arena, ui.session),
            },
            .restart => {
                const preserved = try pool.collectKeptSlots(arena, active);
                const address: flags.Attach.Address = if (active.socket) |path|
                    .{ .unix = path }
                else
                    .{ .fd = active.child.connection.socket.handle };
                const argv = try flags.uiArgs(arena, exe, address, ui_args);
                const next_cwd = try sessionCwd(arena, ui.session);
                var next_env = try init.environ_map.clone(arena);
                if (preserved.slots.len > 0) {
                    try next_env.put(keep_slots_env, try encodeKeptSlots(arena, preserved.slots));
                } else {
                    _ = next_env.swapRemove(keep_slots_env);
                }
                ui.close();
                if (next_cwd.len > 0) {
                    if (std.Io.Dir.cwd().openDir(io, next_cwd, .{})) |dir| {
                        defer dir.close(io);
                        // ziglint-ignore: Z026
                        std.process.setCurrentDir(io, dir) catch {};
                    } else |_| {}
                }
                const err = replaceUi(io, argv, &next_env, preserved.files);
                const what = try arena.print("cannot restart the TUI: {t}", .{err});
                return .{
                    .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                    .session_cwd = next_cwd,
                    .failure = try stopReason(arena, what, "", ui.pane.editor.slice()),
                };
            },
            .new_session => {
                fallback = active;
                active.setActive(false);
                pool.pruneDead(active);
                const next_cwd: std.process.Child.Cwd = if (active.cwd.len > 0)
                    .{ .path = try arena.dupe(u8, active.cwd) }
                else
                    .inherit;
                const next_args = try flags.coreArgs(arena, exe, args, "", null);
                active = pool.openSlot(own_log, .{ .spawn = .{
                    .argv = next_args,
                    .cwd = next_cwd,
                    .environ = init.environ_map,
                } }) catch {
                    active.setActive(true);
                    fallback = null;
                    continue;
                };
                rapid = false;
            },
            .switch_session => {
                const target = ui.takeSwitchTarget() orelse continue;
                defer target.deinit(gpa);
                fallback = active;
                active.setActive(false);
                pool.pruneDead(active);
                if (pool.findAlive(target.id)) |existing| {
                    existing.setActive(true);
                    active = existing;
                    rapid = false;
                    continue;
                }
                const live_sock: ?[]const u8 = target.socket orelse if (runtime_parent) |parent|
                    try runtime.liveSocket(arena, io, parent, target.id)
                else
                    null;
                if (live_sock) |path| if (connectUnixSocket(io, path)) |conn| {
                    active = pool.openSlot(own_log, .{ .adopt = .{ .connection = conn, .socket = path } }) catch {
                        active.setActive(true);
                        fallback = null;
                        continue;
                    };
                    rapid = false;
                    continue;
                };
                const resolved_cwd = try session_dirs.resolveResumeCwd(
                    arena,
                    io,
                    sessions_root,
                    target.id,
                    target.cwd,
                    active.cwd,
                );
                const next_cwd: std.process.Child.Cwd = if (resolved_cwd) |path|
                    .{ .path = try arena.dupe(u8, path) }
                else
                    .inherit;
                const next_args = try flags.coreArgs(arena, exe, args, target.id, null);
                active = pool.openSlot(own_log, .{ .spawn = .{
                    .argv = next_args,
                    .cwd = next_cwd,
                    .environ = init.environ_map,
                } }) catch {
                    active.setActive(true);
                    fallback = null;
                    continue;
                };
                rapid = false;
            },
            .core_ended => {
                if (output.len > 0) logging.writeFileOnly(.err, .tui, "core stopped: {s}", .{output});
                fallback = null;
                pool.remove(active, false);
                const session = ui.session.?;
                if (!saved or session.id.len == 0) {
                    return .{ .failure = try stopReason(
                        arena,
                        "the core stopped, and the session was not saved",
                        output,
                        ui.pane.editor.slice(),
                    ) };
                }
                const soon = started.untilNow(io, .awake).nanoseconds < 2 * std.time.ns_per_s;
                if (soon and rapid) {
                    return .{
                        .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                        .session_cwd = try arena.dupe(u8, session.cwd),
                        .failure = try stopReason(
                            arena,
                            "the core stopped again soon after it started",
                            output,
                            ui.pane.editor.slice(),
                        ),
                    };
                }
                rapid = soon;
                const filed_cwd = savedSessionCwd(arena, io, init.environ_map, session.cwd, session.id);
                const respawn_cwd = filed_cwd orelse session.cwd;
                core_cwd = if (respawn_cwd.len > 0) .{ .path = try arena.dupe(u8, respawn_cwd) } else .inherit;
                const resume_id = if (filed_cwd != null) session.id else "";
                core_args = try flags.coreArgs(arena, exe, args, resume_id, .{
                    .model = try arena.dupe(u8, session.model),
                    .level = session.level,
                });
                active = try pool.openSlot(own_log, .{ .spawn = .{
                    .argv = core_args,
                    .cwd = core_cwd,
                    .environ = init.environ_map,
                } });
            },
            .core_failed => {
                if (output.len > 0) logging.writeFileOnly(.err, .tui, "core failed: {s}", .{output});
                const retry_path: ?[]const u8 = if (fallback == null and output.len == 0)
                    if (active.socket) |path| try arena.dupe(u8, path) else null
                else
                    null;
                pool.remove(active, false);
                if (retry_path) |path| {
                    const deadline = unix_retry_deadline orelse std.Io.Clock.awake.now(io).addDuration(
                        .fromMilliseconds(flags.Attach.listen_timeout_ms),
                    );
                    unix_retry_deadline = deadline;
                    if (retryUnixSocket(io, path, deadline)) |conn| {
                        active = try pool.openSlot(own_log, .{ .adopt = .{ .connection = conn, .socket = path } });
                        continue;
                    }
                    unix_retry_deadline = null;
                }
                if (fallback) |prev| if (!prev.isEnded()) {
                    fallback = null;
                    prev.setActive(true);
                    active = prev;
                    continue;
                };
                return .{
                    .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                    .session_cwd = try sessionCwd(arena, ui.session),
                    .failure = try stopReason(arena, "the core did not start", output, ui.pane.editor.slice()),
                };
            },
        }
    }
}

fn logPath(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    fresh: bool,
) ?[]const u8 {
    const parent = runtime.runtimeParent(arena, io, env) catch return null;
    const pid = std.c.getpid();
    const root = arena.print("{s}/ui-{d}", .{ parent, pid }) catch return null;
    runtime.ensurePrivateParent(io, parent) catch return null;
    if (fresh) {
        runtime.removeStale(gpa, io, parent);
    }
    const cwd: std.Io.Dir = .cwd();
    if (fresh) {
        cwd.deleteTree(io, root) catch return null;
    }
    cwd.createDir(io, root, .fromMode(0o700)) catch |err| {
        if (fresh or err != error.PathAlreadyExists) {
            return null;
        }
        runtime.verifyPrivateDir(io, root) catch return null;
    };
    runtime.writePid(io, root, pid) catch return null;
    return std.Io.Dir.path.join(arena, &.{ root, "core.log" }) catch null;
}

pub fn liveCore(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    session: flags.Flags.Session,
) std.mem.Allocator.Error!?Adopted {
    if (session != .id) return null;
    const parent = runtime.runtimeParent(arena, io, env) catch return null;
    const path = try runtime.liveSocket(arena, io, parent, session.id) orelse return null;
    const connection = connectUnixSocket(io, path) orelse return null;
    return .{ .connection = connection, .socket = path };
}

pub const Adopted = struct {
    connection: std.Io.net.Stream,
    socket: ?[]const u8,
};

pub const Ending = struct {
    session_id: []const u8 = "",
    session_cwd: []const u8 = "",
    failure: ?[]const u8 = null,
};

fn sessionId(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    session: ?protocol.Session,
    saved: bool,
) std.mem.Allocator.Error![]const u8 {
    if (!saved) return "";
    const active = session orelse return "";
    if (savedSessionCwd(arena, io, env, active.cwd, active.id) == null) return "";
    return arena.dupe(u8, active.id);
}

fn savedSessionCwd(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    id: []const u8,
) ?[]const u8 {
    if (id.len != Journal.id_len) return null;
    const root = session_dirs.root(arena, env) catch return null;
    var name_buf: [Journal.id_len + Journal.extension.len]u8 = undefined;
    const name = std.mem.print(&name_buf, "{s}" ++ Journal.extension, .{id}) catch return null;
    if (cwd.len > 0) {
        if (session_dirs.openDirExisting(io, root, cwd)) |dir| {
            defer dir.close(io);
            if (dir.statFile(io, name, .{})) |_| return cwd else |_| {}
            var compressed_buf: [Journal.id_len + Journal.compressed_extension.len]u8 = undefined;
            const compressed = std.mem.print(&compressed_buf, "{s}.gz", .{name}) catch return null;
            if (dir.statFile(io, compressed, .{})) |_| return cwd else |_| {}
        } else |_| {}
    }
    return session_dirs.findSessionCwd(arena, io, root, id) catch null;
}

fn sessionCwd(arena: std.mem.Allocator, session: ?protocol.Session) std.mem.Allocator.Error![]const u8 {
    const active = session orelse return "";
    return arena.dupe(u8, active.cwd);
}

pub fn terminalMode(io: std.Io, file: std.Io.File, env: *const std.process.Environ.Map) std.Io.Terminal.Mode {
    const no_color = if (env.get("NO_COLOR")) |v| v.len > 0 else false;
    const force = if (env.get("CLICOLOR_FORCE")) |v| v.len > 0 and !std.mem.eql(u8, v, "0") else false;
    return std.Io.Terminal.Mode.detect(io, file, no_color, force) catch .no_color;
}

pub fn writeResumeHint(term: std.Io.Terminal, session_id: []const u8) std.Io.Terminal.SetColorError!void {
    if (session_id.len == 0) return;
    try term.setColor(.dim);
    try term.writer.writeAll("Resume this session with:");
    try term.setColor(.reset);
    try term.writer.print("\njig attach {s}\n", .{session_id});
}

const keep_slots_env = "JIG_KEEP_SLOTS";

const KeptSlot = struct {
    fd: std.posix.fd_t,
    pid: u32,
    id: []const u8 = "",
    cwd: []const u8 = "",
    socket: ?[]const u8 = null,
};

fn encodeKeptSlots(arena: std.mem.Allocator, slots: []const KeptSlot) std.mem.Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, slots, .{});
}

fn decodeKeptSlots(arena: std.mem.Allocator, raw: []const u8) []const KeptSlot {
    if (raw.len == 0) return &.{};
    const parsed = std.json.parseFromSliceLeaky([]const KeptSlot, arena, raw, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};
    return parsed;
}

fn takeKeptSlots(arena: std.mem.Allocator, environ: *std.process.Environ.Map) []const KeptSlot {
    const raw = environ.get(keep_slots_env) orelse return &.{};
    const copy = arena.dupe(u8, raw) catch return &.{};
    _ = environ.swapRemove(keep_slots_env);
    return decodeKeptSlots(arena, copy);
}

fn replaceUi(
    io: std.Io,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    inherit_files: []const std.Io.File,
) anyerror {
    var cleared: usize = 0;
    defer for (inherit_files[0..cleared]) |file| {
        _ = std.c.fcntl(file.handle, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    };
    for (inherit_files) |file| {
        if (std.c.fcntl(file.handle, std.c.F.SETFD, @as(c_int, 0)) != 0) return error.Unexpected;
        cleared += 1;
    }
    return std.process.replace(io, .{
        .argv = argv,
        .environ_map = environ,
        .inherit_files = inherit_files,
    });
}

fn stopReason(arena: std.mem.Allocator, what: []const u8, output: []const u8, draft: []const u8) ![]const u8 {
    const shown = std.mem.trim(u8, output, &std.ascii.whitespace);
    return arena.print("{s}{s}{s}{s}{s}", .{
        what,
        if (shown.len == 0) "" else ": ",
        shown,
        if (draft.len == 0) "" else "\nthe prompt that was not sent:\n",
        draft,
    });
}

test "why jig stops names what the core wrote and keeps the prompt that was not sent" {
    const arena = testing.allocator;
    const plain = try stopReason(arena, "the core did not start", " \n", "");
    defer arena.free(plain);
    try testing.expectEqualStrings("the core did not start", plain);
    const full = try stopReason(arena, "the core stopped, and the session was not saved", "boom\n", "one\n\ntwo");
    defer arena.free(full);
    try testing.expectEqualStrings(
        "the core stopped, and the session was not saved: boom\nthe prompt that was not sent:\none\n\ntwo",
        full,
    );
}

test "writeResumeHint prints the resume command only when a session id is present" {
    var empty: std.Io.Writer.Allocating = .init(testing.allocator);
    defer empty.deinit();
    try writeResumeHint(.{ .writer = &empty.writer, .mode = .escape_codes }, "");
    try testing.expectEqualStrings("", empty.written());

    var plain: std.Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try writeResumeHint(.{ .writer = &plain.writer, .mode = .no_color }, "20261124T140607-e3b1d764");
    try testing.expectEqualStrings(
        "Resume this session with:\njig attach 20261124T140607-e3b1d764\n",
        plain.written(),
    );

    var styled: std.Io.Writer.Allocating = .init(testing.allocator);
    defer styled.deinit();
    try writeResumeHint(.{ .writer = &styled.writer, .mode = .escape_codes }, "20261124T140607-e3b1d764");
    try testing.expectEqualStrings(
        "\x1b[2mResume this session with:\x1b[0m\njig attach 20261124T140607-e3b1d764\n",
        styled.written(),
    );
}

test "sessionId returns empty until the session file exists on disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
    const state = try std.Io.Dir.path.join(arena, &.{ base, "state" });

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state);

    const id = "20261124T140607-e3b1d764";
    const session: protocol.Session = .{ .id = id, .model = "", .cwd = work };
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, true));
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, false));

    const root = try session_dirs.root(arena, &env);
    const dir = try session_dirs.openDir(io, root, work);
    defer dir.close(io);
    var journal: Journal = undefined;
    try journal.createDeferred(testing.allocator, io, dir, id, work);
    defer journal.close();

    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, true));
    _ = try journal.user(.{ .text = "hello" }, 0);
    try testing.expectEqualStrings(id, try sessionId(arena, io, &env, session, true));
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, false));

    const moved: protocol.Session = .{ .id = id, .model = "", .cwd = other };
    try testing.expectEqualStrings(id, try sessionId(arena, io, &env, moved, true));
    try testing.expectEqualStrings(work, savedSessionCwd(arena, io, &env, other, id).?);
}

test "session_list merges saved sessions, live unrecorded cores, and older-core locks" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var temp: helpers.TempDir = try .init(io);
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "sessions");
    try temp.dir.createDirPath(io, "work");
    try temp.dir.createDirPath(io, "other");
    try temp.dir.createDirPath(io, "runtime");

    const sessions_root = try std.Io.Dir.path.join(arena, &.{ temp.path(), "sessions" });
    const work = try std.Io.Dir.path.join(arena, &.{ temp.path(), "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ temp.path(), "other" });
    const runtime_parent = try std.Io.Dir.path.join(arena, &.{ temp.path(), "runtime" });

    const work_dir = try session_dirs.openDir(io, sessions_root, work);
    defer work_dir.close(io);

    const idle_id = "20260101T000001-00000001";
    var j1: Journal = undefined;
    try j1.create(io, work_dir, idle_id, work);
    _ = try j1.user(.{ .text = "saved prompt" }, 1000);
    j1.close();

    const old_id = "20260101T000002-00000002";
    var j2: Journal = undefined;
    try j2.create(io, work_dir, old_id, work);
    _ = try j2.user(.{ .text = "older core prompt" }, 2000);
    defer j2.close();

    const live_id = "20260101T000003-00000003";
    const live_dir = try std.Io.Dir.path.join(arena, &.{ runtime_parent, live_id });
    try std.Io.Dir.cwd().createDirPath(io, live_dir);
    try runtime.writePid(io, live_dir, std.c.getpid());
    const sock_path = try std.Io.Dir.path.join(arena, &.{ live_dir, runtime.socket_name });

    var builder: Registry.Builder = try .init(arena);
    const registry = builder.registry();
    const core = try Core.init(testing.allocator, io, .{
        .cwd = work,
        .session_id = live_id,
        .environ = testing.environ,
        .providers = &.{},
        .base_prompt = "",
        .registry = &registry,
        .models = &.{},
        .model = null,
    });
    defer core.deinit();
    try core.start();

    var socket_ui: remote.SocketUi = .{ .core = core };
    var sock = try runtime.Socket.listen(testing.allocator, io, live_dir, .{ .ui = socket_ui.ui() });
    defer sock.destroy();

    const known = [_]session_list.Known{.{
        .id = "20260101T000004-00000004",
        .cwd = other,
        .preview = "other project",
        .state = .running,
    }};

    const cwd_entries = try session_list.list(testing.allocator, io, sessions_root, runtime_parent, work, &known);
    defer session_list.freeEntries(testing.allocator, cwd_entries);
    try testing.expectEqual(@as(usize, 3), cwd_entries.len);
    try testing.expectEqualStrings(live_id, cwd_entries[0].id);
    try testing.expectEqual(session_list.LiveState.idle, cwd_entries[0].live.?);
    try testing.expectEqualStrings(sock_path, cwd_entries[0].socket.?);
    try testing.expect(!cwd_entries[0].olderCore());
    var saw_older = false;
    var saw_idle = false;
    for (cwd_entries[1..]) |entry| {
        if (std.mem.eql(u8, entry.id, old_id)) {
            try testing.expect(entry.olderCore());
            saw_older = true;
        } else if (std.mem.eql(u8, entry.id, idle_id)) {
            try testing.expect(!entry.locked);
            try testing.expect(!entry.olderCore());
            saw_idle = true;
        }
    }
    try testing.expect(saw_older);
    try testing.expect(saw_idle);

    const all_entries = try session_list.list(testing.allocator, io, sessions_root, runtime_parent, null, &known);
    defer session_list.freeEntries(testing.allocator, all_entries);
    try testing.expectEqual(@as(usize, 4), all_entries.len);
}

test "logPath wipes the process directory when fresh and keeps it when reused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const root = tmp.path();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("TMPDIR", root);
    try env.put("XDG_RUNTIME_DIR", root);

    const first = logPath(testing.allocator, arena, testing.io, &env, true).?;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = first, .data = "old" });
    const reused = logPath(testing.allocator, arena, testing.io, &env, false).?;
    try testing.expectEqualStrings(first, reused);
    const kept_data = try std.Io.Dir.cwd().readFileAlloc(testing.io, reused, arena, .limited(64));
    try testing.expectEqualStrings("old", kept_data);

    const reset = logPath(testing.allocator, arena, testing.io, &env, true).?;
    try testing.expectEqualStrings(first, reset);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, reset, .{}));
}

test "kept background slots round-trip through JIG_KEEP_SLOTS and are stripped from env" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = [_]KeptSlot{
        .{ .fd = 7, .pid = 1234, .id = "20261202T180000-01234567", .cwd = "/tmp/my project:1" },
        .{
            .fd = 9,
            .pid = 0,
            .id = "20261202T180001-89abcdef",
            .cwd = "/tmp/other",
            .socket = "/tmp/run/sock",
        },
    };
    const encoded = try encodeKeptSlots(arena, &original);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(keep_slots_env, encoded);

    const taken = takeKeptSlots(arena, &env);
    try testing.expectEqual(@as(?[]const u8, null), env.get(keep_slots_env));
    try testing.expectEqual(original.len, taken.len);
    for (original, taken) |want, got| {
        try testing.expectEqual(want.fd, got.fd);
        try testing.expectEqual(want.pid, got.pid);
        try testing.expectEqualStrings(want.id, got.id);
        try testing.expectEqualStrings(want.cwd, got.cwd);
        if (want.socket) |ws| {
            try testing.expectEqualStrings(ws, got.socket.?);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), got.socket);
        }
    }

    try testing.expectEqual(@as(usize, 0), decodeKeptSlots(arena, "not json").len);
}

test "SessionPool keeps background core alive across adopt and reaps its PID" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = try tmp.env(arena);
    const exe = try helpers.builtJig(testing.allocator, testing.io);
    defer testing.allocator.free(exe);

    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();

    var pool: SessionPool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .ui = ui,
        .sessions_root = null,
        .runtime_parent = null,
    };
    defer pool.disconnectAll();

    const active_slot = try pool.openSlot(null, .{ .spawn = .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .cwd = .{ .dir = tmp.dir },
        .environ = &env,
    } });
    active_slot.setActive(false);

    const bg_slot = try pool.openSlot(null, .{ .spawn = .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .cwd = .{ .dir = tmp.dir },
        .environ = &env,
    } });
    bg_slot.setActive(false);
    bg_slot.id = try testing.allocator.dupe(u8, "20261202T190000-abcdef01");
    bg_slot.cwd = try testing.allocator.dupe(u8, tmp.path());
    active_slot.setActive(true);

    const bg_pid = bg_slot.child.processId().?;
    const preserved = try pool.collectKeptSlots(arena, active_slot);
    try testing.expectEqual(@as(usize, 1), preserved.slots.len);
    try testing.expectEqual(@as(usize, 2), preserved.files.len);
    try testing.expectEqual(bg_slot.child.connection.socket.handle, preserved.slots[0].fd);
    try testing.expectEqual(@as(u32, @intCast(bg_pid)), preserved.slots[0].pid);
    try testing.expectEqualStrings("20261202T190000-abcdef01", preserved.slots[0].id);
    try testing.expectEqualStrings(tmp.path(), preserved.slots[0].cwd);

    try testing.expectEqual(bg_slot, pool.findAlive("20261202T190000-abcdef01").?);
    pool.remove(bg_slot, false);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(bg_pid, @fromBackingInt(0)));
}

test "retryUnixSocket reconnects when a restarting socket binds before the deadline" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const path = "restarting.sock";
        const Binder = struct {
            fn run(binder_io: std.Io, socket_path: []const u8) !void {
                try std.Io.sleep(binder_io, .fromMilliseconds(200), .awake);
                const address = try runtime.unixAddress(socket_path);
                var server = try address.listen(binder_io, .{});
                defer server.deinit(binder_io);
                var peer = try server.accept(binder_io);
                peer.close(binder_io);
            }
        };
        var binder = try io.concurrent(Binder.run, .{ io, path });
        defer binder.cancel(io) catch {};

        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(1000));
        const connected = retryUnixSocket(io, path, deadline) orelse return error.TestUnexpectedResult;
        connected.close(io);
        try binder.await(io);

        const short_deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(50));
        try testing.expectEqual(@as(?std.Io.net.Stream, null), retryUnixSocket(io, "never.sock", short_deadline));
    }
}

const testing = std.testing;

test "the default TUI options round-trip through ui_attach and expand to the default chrome" {
    var t: extension.TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    const arena = t.dir.arena();
    const options = try tuiOptions(&t, try attachTui(&t));
    var acting = sample_status;
    acting.activity = .{ .text = "Working", .progress = 45 };
    const statuses = [_]ui_status.Status{
        sample_status,
        acting,
        .{ .model = "m", .cwd = "/" },
        .{
            .model = "m",
            .cwd = "/",
            .usage = .{ .output = 3 },
            .cost = .{ .unpriced = 1 },
            .context = .{ .tokens = 750, .window = 1000 },
        },
        .{ .model = "m", .cwd = "/home/u/src", .home = "/home/u/" },
    };
    for (statuses) |status| {
        try testing.expectEqual(tui_options.default_footer.len, options.footer.?.len);
        for (tui_options.default_footer, options.footer.?) |row, made| {
            try expectSameRow(
                arena,
                try tui_chrome.expandRow(arena, row, status),
                try tui_chrome.expandRow(arena, made, status),
            );
        }
        try expectSameRow(
            arena,
            try tui_chrome.expandRow(arena, tui_options.default_editor.top, status),
            try tui_chrome.expandRow(arena, options.editor.?.top, status),
        );
        try expectSameRow(
            arena,
            try tui_chrome.expandRow(arena, tui_options.default_editor.bottom, status),
            try tui_chrome.expandRow(arena, options.editor.?.bottom, status),
        );
    }
}

test "examples/tui set the footer with cache hit rate and add run time to the editor border" {
    var t: extension.TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.host.setModuleDirs(&.{"examples"});
    try t.loadClean("require(\"tui.footer\") require(\"tui.editor\")");
    const arena = t.dir.arena();
    const ui = try attachTui(&t);

    const options = try tuiOptions(&t, ui);
    const cached = options.footer.?;
    try testing.expectEqual(@as(usize, 2), cached.len);
    const top_row = try tui_chrome.expandRow(arena, cached[0], sample_status);
    try testing.expectEqualStrings("/work", try tui_row.plain(arena, top_row[0]));
    const bottom = try tui_chrome.expandRow(arena, cached[1], sample_status);
    try testing.expectEqual(@as(usize, 3), bottom.len);
    try testing.expectEqualStrings("↑12k ↓1.2k R8.3k $0.012 95.4%/1M", try tui_row.plain(arena, bottom[0]));
    try testing.expectEqual(content.Role.err, bottom[0][bottom[0].len - 1].style.role);
    try testing.expectEqualStrings("cache 40%", bottom[1][0].text);
    try testing.expectEqual(content.Role.muted, bottom[1][0].style.role);
    try testing.expectEqualStrings("fake/model • high", try tui_row.plain(arena, bottom[2]));
    const empty_status: ui_status.Status = .{ .model = "m", .cwd = "/" };
    const uncached_bottom = try tui_chrome.expandRow(arena, cached[1], empty_status);
    try testing.expectEqualStrings("", try tui_row.plain(arena, uncached_bottom[1]));

    const editor = options.editor.?;
    var running = sample_status;
    running.activity = .{ .text = "Working" };
    try running.agent_vars.put(arena, "elapsed", "\"1m 23s\"");
    const expanded_top = try tui_chrome.expandRow(arena, editor.top, running);
    try testing.expectEqualStrings("  Working 1m 23s ", try tui_row.plain(arena, expanded_top[0]));
    try testing.expect(expanded_top[0][1].animation == .frames);
    const idle = try tui_chrome.expandRow(arena, editor.top, sample_status);
    try expectSameRow(
        arena,
        try tui_chrome.expandRow(arena, tui_options.default_editor.top, sample_status),
        idle,
    );
}

test "examples/tui/editor.lua formats elapsed time on ticks and clears on run_end and agent_quiescent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const AgentVars = struct {
            const Self = @This();
            vars: Vars,
            def: agents.Definition = .{ .name = "default", .description = "" },

            fn set(
                ctx: *anyopaque,
                _: []const u8,
                name: []const u8,
                json: ?[]const u8,
                persist: bool,
            ) std.mem.Allocator.Error!void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                try self.vars.set(name, json, persist);
            }

            fn metadata(
                ctx: *anyopaque,
                arena: std.mem.Allocator,
                id: []const u8,
            ) std.mem.Allocator.Error!?tools.Context.Metadata {
                const self: *Self = @ptrCast(@alignCast(ctx));
                return .{
                    .agent_id = try arena.dupe(u8, id),
                    .agent = &self.def,
                };
            }
        };
        var state: AgentVars = .{ .vars = .init(testing.allocator, io) };
        defer state.vars.deinit();
        var clock: std.atomic.Value(i64) = .init(10_000);
        var t: extension.TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.now_ms = &clock;
        t.host.core = .{
            .ctx = &state,
            .set_agent_var = AgentVars.set,
            .agent_metadata = AgentVars.metadata,
        };
        try t.host.setModuleDirs(&.{"examples"});
        try t.loadClean("require(\"tui.editor\")");
        t.host.startBackground();
        defer _ = t.host.stopBackground(null);

        const made = t.builder.registry();
        const def: agents.Definition = .{ .name = "default", .description = "" };
        const run: tools.Context.Metadata = .{ .agent_id = "s1", .agent = &def };
        made.runStart(run, null, null);
        {
            const got = (try state.vars.get(testing.allocator, "elapsed")).?;
            defer testing.allocator.free(got);
            try testing.expectEqualStrings("\"0s\"", got);
        }

        const cases = [_]struct { ms: i64, want: []const u8 }{
            .{ .ms = 5_000, .want = "\"0s\"" },
            .{ .ms = 93_000, .want = "\"1m 23s\"" },
            .{ .ms = 3_670_000, .want = "\"1h 01m\"" },
        };
        for (cases) |case| {
            clock.store(case.ms, .release);
            try std.Io.sleep(io, .fromSeconds(1), .awake);
            for (0..100) |_| {
                const got = try state.vars.get(testing.allocator, "elapsed");
                if (got) |text| {
                    defer testing.allocator.free(text);
                    if (std.mem.eql(u8, text, case.want)) break;
                }
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
            }
            const got = (try state.vars.get(testing.allocator, "elapsed")).?;
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(case.want, got);
        }

        made.runEnd(run, null);
        try testing.expectEqual(null, try state.vars.get(testing.allocator, "elapsed"));

        clock.store(20_000, .release);
        made.runStart(run, null, null);
        const again = (try state.vars.get(testing.allocator, "elapsed")).?;
        testing.allocator.free(again);
        made.agentQuiescent(run, .completed, null, null);
        try testing.expectEqual(null, try state.vars.get(testing.allocator, "elapsed"));
    }
}

test "ui_attach hooks can assign a required theme module or tweak single theme slots" {
    var t: extension.TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    _ = try t.dir.write("themes/sample.lua",
        \\return {
        \\  roles = {
        \\    normal = { fg = "#d8dee9", bg = "#2e3440" },
        \\    accent = "#88c0d0",
        \\    error = "#bf616a",
        \\  },
        \\  syntax = {
        \\    keyword = { fg = "#81a1c1", bold = true },
        \\  },
        \\  ui = {
        \\    editor_border = "#5e81ac",
        \\    selection = { bg = "#434c5e" },
        \\  },
        \\}
    );
    try t.host.setModuleDirs(&.{t.dir.root});
    try t.loadClean(
        \\jig.on("ui_attach", function(_, event)
        \\  if event.name ~= "tui" then return end
        \\  event.options.theme = require("themes.sample")
        \\end)
    );
    const loaded = try tuiOptions(&t, try attachTui(&t));
    const look: tui_options.Look = .of(loaded);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x2e, 0x34, 0x40 } }, look.theme.role(.normal).bg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, look.theme.heading.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x5e, 0x81, 0xac } }, look.theme.editor_border.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x43, 0x4c, 0x5e } }, look.theme.selection.bg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x81, 0xa1, 0xc1 } }, look.theme.syntaxStyle(.keyword).fg);

    var partial: extension.TestHost = undefined;
    try partial.init(testing.io, .{});
    defer partial.deinit();
    try partial.loadClean(
        \\jig.on("ui_attach", function(_, event)
        \\  if event.name ~= "tui" then return end
        \\  event.options.theme.roles.accent = "#88c0d0"
        \\  event.options.theme.ui.footer = 2
        \\end)
    );
    const tweaked = try tuiOptions(&partial, try attachTui(&partial));
    const tweaked_look: tui_options.Look = .of(tweaked);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, tweaked_look.theme.heading.fg);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, tweaked_look.theme.footer.fg);

    const empty: tui_options.Options = .{};
    const defaults = try std.json.Stringify.valueAlloc(partial.dir.arena(), empty, .{});
    const valid = try ui_options.unknown(
        partial.dir.arena(),
        defaults,
        "{\"theme\":{\"roles\":{\"accent\":\"#88c0d0\"},\"ui\":{\"editor_border\":\"#5e81ac\"}}}",
        &.{"modes"},
    );
    try testing.expectEqual(@as(usize, 0), valid.len);
    const typos = try ui_options.unknown(
        partial.dir.arena(),
        defaults,
        "{\"theme\":{\"ui\":{\"editor_bordr\":\"#5e81ac\"}}}",
        &.{"modes"},
    );
    try testing.expectEqual(@as(usize, 1), typos.len);
    try testing.expectEqualStrings("theme.ui.editor_bordr", typos[0]);
}

const sample_status: ui_status.Status = .{
    .model = "fake/model",
    .level = .high,
    .cwd = "/work",
    .usage = .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    .cost = .{ .usd = 0.0123 },
    .context = .{ .tokens = 1_000_000, .window = 1_048_576 },
};

fn attachTui(t: *extension.TestHost) !Ui {
    const arena = t.dir.arena();
    const empty: tui_options.Options = .{};
    const options_json = try std.json.Stringify.valueAlloc(arena, empty, .{});
    const attaching: Ui = .{ .name = tui_options.name, .options_json = options_json };
    return t.builder.registry().uiAttach(arena, attaching, null);
}

fn tuiOptions(t: *extension.TestHost, ui: Ui) !tui_options.Options {
    var problem: []const u8 = "";
    return tui_options.read(t.dir.arena(), ui.options_json, &problem);
}

fn expectSameRow(arena: std.mem.Allocator, expected: tui_chrome.Row, row: tui_chrome.Row) !void {
    try testing.expectEqual(expected.len, row.len);
    for (expected, row) |want, got| {
        try testing.expectEqualDeep(try spansWithText(arena, want), try spansWithText(arena, got));
    }
}

fn spansWithText(arena: std.mem.Allocator, segment: tui_row.Segment) ![]const tui_row.Span {
    var spans: std.ArrayList(tui_row.Span) = .empty;
    for (segment) |span| if (span.text.len > 0) try spans.append(arena, span);
    return spans.items;
}

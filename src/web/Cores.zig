//! Tracks Jig cores served by the web UI proxy: spawned `jig serve --stdio`
//! cores and live cores discovered from runtime sockets.

const std = @import("std");

const protocol = @import("../protocol/protocol.zig");
const session_dirs = @import("../session/dirs.zig");
const session_list = @import("../session/list.zig");
const runtime = @import("../runtime/runtime.zig");
const tripwire = @import("../base/tripwire.zig");
const wire = @import("../protocol/wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Settle = enum { restart, end };

pub const Target = union(enum) {
    spawned: *SpawnedCore,
    live: []const u8,

    pub fn socketPath(self: Target, arena: Allocator, io: Io, runtime_parent: []const u8) ![]const u8 {
        return switch (self) {
            .spawned => |core| core.socketPath(arena, runtime_parent, 10_000),
            .live => |path| {
                if (!socketAccepts(io, path)) return error.Unavailable;
                return path;
            },
        };
    }
};

/// A `jig serve --stdio` core started by the proxy. Its stdin stays open while
/// the proxy runs so the core stays alive until closed or stopped.
pub const KeptCore = struct {
    pid: u32 = 0,
    stdin: Io.File.Handle,
    stdout: Io.File.Handle,
    id: []const u8 = "",
};

pub const SpawnedCore = struct {
    gpa: Allocator,
    io: Io,
    process: std.process.Child,
    stdin: ?Io.File,
    stdout: Io.File,
    stdin_lock: Io.Mutex = .init,
    state_lock: Io.Mutex = .init,
    next_id: u32 = 1,
    waiting_id: u64 = 0,
    waiting_session: ?[]u8 = null,
    waiting_done: Io.Event = .unset,
    ended: Io.Event = .unset,
    keep_fds: std.atomic.Value(bool) = .init(false),
    changed: *Io.Event,
    id: ?[]u8 = null,
    reader_task: ?Io.Future(void) = null,

    const start_tw = tripwire.Module(enum {
        spawn_child,
        spawn_reader,
    }, error{ OutOfMemory, ConcurrencyUnavailable });

    const socket_path_tw = tripwire.Module(enum {
        dupe_id,
    }, error{OutOfMemory});

    pub fn start(
        gpa: Allocator,
        io: Io,
        argv: []const []const u8,
        cwd_path: ?[]const u8,
        env: *const std.process.Environ.Map,
        changed: *Io.Event,
    ) !*SpawnedCore {
        const self = try gpa.create(SpawnedCore);
        errdefer gpa.destroy(self);

        var cwd_dir: ?Io.Dir = null;
        if (cwd_path) |path| if (path.len > 0) {
            cwd_dir = Io.Dir.cwd().openDir(io, path, .{}) catch null;
        };
        defer if (cwd_dir) |d| d.close(io);

        try start_tw.check(.spawn_child);
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd_dir) |d| .{ .dir = d } else .inherit,
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        const stdin = child.stdin.?;
        const stdout = child.stdout.?;
        child.stdin = null;
        child.stdout = null;
        errdefer {
            stdin.close(io);
            stdout.close(io);
            child.kill(io);
        }

        self.* = .{
            .gpa = gpa,
            .io = io,
            .process = child,
            .stdin = stdin,
            .stdout = stdout,
            .changed = changed,
        };
        try start_tw.check(.spawn_reader);
        self.reader_task = try io.concurrent(readLoop, .{self});
        return self;
    }

    pub fn adopt(
        gpa: Allocator,
        io: Io,
        kept: KeptCore,
        changed: *Io.Event,
    ) !*SpawnedCore {
        if (kept.stdin < 3 or kept.stdout < 3) return error.InvalidFd;
        _ = std.c.fcntl(kept.stdin, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        _ = std.c.fcntl(kept.stdout, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        const stdin_file: Io.File = .{ .handle = kept.stdin, .flags = .{ .nonblocking = false } };
        const stdout_file: Io.File = .{ .handle = kept.stdout, .flags = .{ .nonblocking = false } };
        errdefer {
            stdin_file.close(io);
            stdout_file.close(io);
        }

        const self = try gpa.create(SpawnedCore);
        errdefer gpa.destroy(self);

        const owned_id: ?[]u8 = if (kept.id.len > 0) try gpa.dupe(u8, kept.id) else null;
        errdefer if (owned_id) |sid| gpa.free(sid);

        var process: std.process.Child = .{
            .id = null,
            .thread_handle = undefined,
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        if (std.math.cast(std.process.Child.Id, kept.pid)) |pid| {
            if (pid > 0 and std.c.waitpid(pid, null, std.c.W.NOHANG) == 0) {
                process.id = pid;
            }
        }

        self.* = .{
            .gpa = gpa,
            .io = io,
            .process = process,
            .stdin = stdin_file,
            .stdout = stdout_file,
            .changed = changed,
            .id = owned_id,
        };
        self.reader_task = try io.concurrent(readLoop, .{self});
        return self;
    }

    fn readLoop(self: *SpawnedCore) void {
        defer {
            if (!self.keep_fds.load(.acquire)) {
                self.stdout.close(self.io);
                self.ended.set(self.io);
                self.state_lock.lockUncancelable(self.io);
                self.waiting_done.set(self.io);
                self.state_lock.unlock(self.io);
                self.changed.set(self.io);
            }
        }
        var buf: [4096]u8 = undefined;
        var reader = self.stdout.readerStreaming(self.io, &buf);
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();

        while (true) {
            line.clearRetainingCapacity();
            _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(256 * 1024)) catch return;
            _ = reader.interface.takeByte() catch return;
            self.handleStdoutLine(line.written());
        }
    }

    fn handleStdoutLine(self: *SpawnedCore, raw: []const u8) void {
        if (raw.len == 0) return;
        const methods: wire.Methods = .{ .of = statusMethod };
        const message = wire.readMessage(self.gpa, raw, methods) catch return;
        defer message.deinit(self.gpa);
        const resp = switch (message) {
            .response => |r| r,
            else => return,
        };
        const info = switch (resp.outcome) {
            .result => |res| switch (res) {
                .status => |s| s,
                else => return,
            },
            .err => return,
        };
        self.state_lock.lockUncancelable(self.io);
        defer self.state_lock.unlock(self.io);
        if (self.waiting_id == resp.id and info.id.len > 0) {
            if (self.waiting_session) |old| self.gpa.free(old);
            self.waiting_session = self.gpa.dupe(u8, info.id) catch null;
            self.waiting_done.set(self.io);
        }
    }

    fn statusMethod(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
        return .status;
    }

    fn queryStatusId(self: *SpawnedCore, arena: Allocator, timeout_ms: u64) ?[]const u8 {
        self.state_lock.lockUncancelable(self.io);
        const req_id = self.next_id;
        self.next_id += 1;
        self.waiting_id = req_id;
        if (self.waiting_session) |old| {
            self.gpa.free(old);
            self.waiting_session = null;
        }
        self.waiting_done.reset();
        self.state_lock.unlock(self.io);

        if (!self.writeStatusRequest(req_id)) return null;

        self.waiting_done.waitTimeout(self.io, .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(timeout_ms)),
            .clock = .awake,
        } }) catch {}; // ziglint-ignore: Z026

        self.state_lock.lockUncancelable(self.io);
        defer self.state_lock.unlock(self.io);
        self.waiting_id = 0;
        const found = self.waiting_session orelse return null;
        return arena.dupe(u8, found) catch null;
    }

    fn writeStatusRequest(self: *SpawnedCore, req_id: u32) bool {
        self.stdin_lock.lockUncancelable(self.io);
        defer self.stdin_lock.unlock(self.io);
        const stdin = self.stdin orelse return false;
        var buf: [128]u8 = undefined;
        var writer = stdin.writerStreaming(self.io, &buf);
        wire.writeRequest(&writer.interface, .{ .id = req_id, .method = .status }) catch return false;
        writer.interface.flush() catch return false;
        return true;
    }

    /// Waits until the spawned core reports a session id and accepts connections on its socket.
    pub fn socketPath(self: *SpawnedCore, arena: Allocator, runtime_parent: []const u8, timeout_ms: u64) ![]const u8 {
        const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        while (!self.ended.isSet() and Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms) {
            if (self.queryStatusId(arena, 1000)) |sid| {
                const path = try Io.Dir.path.join(arena, &.{ runtime_parent, sid, "sock" });
                if (socketAccepts(self.io, path)) {
                    self.state_lock.lockUncancelable(self.io);
                    defer self.state_lock.unlock(self.io);
                    try socket_path_tw.check(.dupe_id);
                    const copy = try self.gpa.dupe(u8, sid);
                    if (self.id) |old| self.gpa.free(old);
                    self.id = copy;
                    return path;
                }
            }
            self.ended.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(50),
                .clock = .awake,
            } }) catch {}; // ziglint-ignore: Z026
        }
        return error.Unavailable;
    }

    pub fn currentId(self: *SpawnedCore, arena: Allocator) ?[]const u8 {
        self.state_lock.lockUncancelable(self.io);
        defer self.state_lock.unlock(self.io);
        const sid = self.id orelse return null;
        return arena.dupe(u8, sid) catch null;
    }

    pub fn isRunning(self: *const SpawnedCore) bool {
        return !self.ended.isSet();
    }

    pub fn closeAndDestroy(self: *SpawnedCore) u8 {
        self.stdin_lock.lockUncancelable(self.io);
        if (self.stdin) |stdin| {
            stdin.close(self.io);
            self.stdin = null;
        }
        self.stdin_lock.unlock(self.io);

        self.ended.waitTimeout(self.io, .{ .duration = .{
            .raw = .fromSeconds(5),
            .clock = .awake,
        } }) catch {
            self.process.kill(self.io);
        };
        if (self.reader_task) |*task| task.await(self.io);
        const code: u8 = if (self.process.id != null)
            termCode(self.process.wait(self.io) catch std.process.Child.Term{ .exited = 1 })
        else
            0;

        if (self.id) |sid| self.gpa.free(sid);
        if (self.waiting_session) |sid| self.gpa.free(sid);
        const gpa = self.gpa;
        self.* = undefined;
        gpa.destroy(self);
        return code;
    }
};

fn termCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |c| c,
        else => 1,
    };
}

pub const First = union(enum) {
    spawned: *SpawnedCore,
    live: []const u8,
};

const Cores = @This();

gpa: Allocator,
io: Io,
env: *const std.process.Environ.Map,
jig_exe: []const u8,
base_args: []const []const u8,
runtime_parent: []const u8,
sessions_root: ?[]const u8,
first: ?First = null,
started: std.ArrayList(*SpawnedCore) = .empty,
lock: Io.Mutex = .init,
open_lock: Io.Mutex = .init,
changed: Io.Event = .unset,

pub fn init(
    target: *Cores,
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    jig_exe: []const u8,
    core_args: []const []const u8,
    runtime_parent: []const u8,
    sessions_root: ?[]const u8,
) !void {
    const base_args = try withoutSessionArgs(gpa, core_args);
    target.* = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .jig_exe = jig_exe,
        .base_args = base_args,
        .runtime_parent = runtime_parent,
        .sessions_root = sessions_root,
    };
}

pub fn close(self: *Cores) u8 {
    const gpa = self.gpa;
    self.lock.lockUncancelable(self.io);
    const list = self.started.toOwnedSlice(gpa) catch &.{};
    self.lock.unlock(self.io);
    defer gpa.free(list);

    var first_code: u8 = 0;
    for (list, 0..) |core, i| {
        const code = core.closeAndDestroy();
        if (i == 0) first_code = code;
    }
    gpa.free(self.base_args);
    self.* = undefined;
    return first_code;
}

pub const ReloadHandover = struct {
    cores: []const KeptCore,
    files: []const Io.File,
};

pub fn prepareReload(self: *Cores, arena: Allocator) !ReloadHandover {
    const gpa = self.gpa;
    self.lock.lockUncancelable(self.io);
    const list = self.started.toOwnedSlice(gpa) catch &.{};
    self.lock.unlock(self.io);
    defer gpa.free(list);

    var kept: std.ArrayList(KeptCore) = .empty;
    var files: std.ArrayList(Io.File) = .empty;
    errdefer for (files.items) |file| file.close(self.io);

    for (list) |core| {
        if (!core.isRunning() or core.stdin == null) {
            _ = core.closeAndDestroy();
            continue;
        }
        core.keep_fds.store(true, .release);
        if (core.reader_task) |*task| task.cancel(self.io);
        if (core.ended.isSet()) {
            core.keep_fds.store(false, .release);
            _ = core.closeAndDestroy();
            continue;
        }
        const stdin_file = core.stdin.?;
        const stdout_file = core.stdout;
        const pid: u32 = if (core.process.id) |id| std.math.cast(u32, id) orelse 0 else 0;
        const sid = if (core.id) |s| try arena.dupe(u8, s) else "";
        try kept.append(arena, .{
            .pid = pid,
            .stdin = stdin_file.handle,
            .stdout = stdout_file.handle,
            .id = sid,
        });
        try files.append(arena, stdin_file);
        try files.append(arena, stdout_file);
        if (core.id) |s| gpa.free(s);
        if (core.waiting_session) |s| gpa.free(s);
        core.* = undefined;
        gpa.destroy(core);
    }

    gpa.free(self.base_args);
    self.* = undefined;
    return .{ .cores = kept.items, .files = files.items };
}

pub fn adoptCore(self: *Cores, kept: KeptCore) !*SpawnedCore {
    const core = try SpawnedCore.adopt(self.gpa, self.io, kept, &self.changed);
    errdefer _ = core.closeAndDestroy();
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    try self.started.append(self.gpa, core);
    return core;
}

const start_core_tw = tripwire.Module(enum {
    append_started,
}, error{OutOfMemory});

pub fn startCore(self: *Cores, extra_args: []const []const u8, cwd_path: ?[]const u8) !*SpawnedCore {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ self.jig_exe, "serve", "--stdio" });
    try argv.appendSlice(arena, extra_args);

    const core = try SpawnedCore.start(self.gpa, self.io, argv.items, cwd_path, self.env, &self.changed);
    errdefer _ = core.closeAndDestroy();
    _ = try core.socketPath(arena, self.runtime_parent, 10_000);
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    try start_core_tw.check(.append_started);
    try self.started.append(self.gpa, core);
    return core;
}

pub fn running(self: *Cores) bool {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    for (self.started.items) |core| {
        if (core.isRunning()) return true;
    }
    return false;
}

pub fn firstLiveAlive(self: *const Cores) bool {
    const first = self.first orelse return true;
    return switch (first) {
        .spawned => false,
        .live => |path| liveAlive(self.io, path),
    };
}

pub fn findSpawned(self: *Cores, sid: []const u8) ?*SpawnedCore {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    for (self.started.items) |core| {
        if (!core.isRunning()) continue;
        core.state_lock.lockUncancelable(self.io);
        const matches = if (core.id) |id| std.mem.eql(u8, id, sid) else false;
        core.state_lock.unlock(self.io);
        if (matches) return core;
    }
    return null;
}

pub fn resolveTarget(self: *Cores, arena: Allocator, sid: []const u8) !?Target {
    if (sid.len == 0) {
        const first = self.first orelse return null;
        return switch (first) {
            .spawned => |core| .{ .spawned = core },
            .live => |path| .{ .live = path },
        };
    }
    if (!session_dirs.validSessionId(sid)) return error.NotFound;
    if (self.findSpawned(sid)) |core| return .{ .spawned = core };
    const path = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    return .{ .live = path };
}

pub const OpenError = error{ NotFound, Unavailable, OutOfMemory };

/// Ensures a core is running `sid` (or picks a default session when `sid` is empty).
/// Returns null when no live session exists and no target core is attached.
pub fn openSession(self: *Cores, arena: Allocator, sid: []const u8, cwd: ?[]const u8) OpenError!?[]const u8 {
    self.open_lock.lockUncancelable(self.io);
    defer self.open_lock.unlock(self.io);

    if (sid.len == 0) return self.openDefault(arena);
    if (std.mem.eql(u8, sid, "new")) {
        const core = self.startCore(self.base_args, cwd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unavailable,
        };
        return core.currentId(arena) orelse error.Unavailable;
    }
    if (!session_dirs.validSessionId(sid)) return error.NotFound;
    if (self.findSpawned(sid) != null) return sid;
    const sock = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    if (socketAccepts(self.io, sock)) return sid;

    const saved_cwd: ?[]const u8 = if (self.sessions_root) |root|
        (session_dirs.findSessionCwd(arena, self.io, root, sid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unavailable,
        })
    else
        null;
    const found_cwd = saved_cwd orelse return error.NotFound;
    const resume_cwd = try session_dirs.resolveResumeCwd(
        arena,
        self.io,
        self.sessions_root,
        sid,
        found_cwd,
        null,
    );

    const entries = self.collectSessions(arena, true, "") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unavailable,
    };
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, sid) and entry.older_core) return error.NotFound;
    }

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, self.base_args);
    try args.appendSlice(arena, &.{ "--session", sid });
    const core = self.startCore(args.items, resume_cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unavailable,
    };
    return core.currentId(arena) orelse error.Unavailable;
}

pub const UnloadError = error{ NotFound, NotLoaded, Failed, OutOfMemory };

pub fn unloadSession(
    self: *Cores,
    arena: Allocator,
    sid: []const u8,
    ctx: *anyopaque,
    on_disconnect: *const fn (*anyopaque, []const u8) void,
) UnloadError!void {
    self.open_lock.lockUncancelable(self.io);
    defer self.open_lock.unlock(self.io);

    if (!session_dirs.validSessionId(sid)) return error.NotFound;

    self.lock.lockUncancelable(self.io);
    var found: ?*SpawnedCore = null;
    for (self.started.items, 0..) |core, idx| {
        core.state_lock.lockUncancelable(self.io);
        const matches = if (core.id) |id| std.mem.eql(u8, id, sid) else false;
        core.state_lock.unlock(self.io);
        if (matches) {
            found = self.started.swapRemove(idx);
            if (self.first) |first| switch (first) {
                .spawned => |first_core| if (first_core == found.?) {
                    self.first = null;
                },
                .live => {},
            };
            break;
        }
    }
    self.lock.unlock(self.io);

    if (found) |core| {
        on_disconnect(ctx, sid);
        _ = core.closeAndDestroy();
        self.changed.set(self.io);
        return;
    }

    const sock = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    if (!socketAccepts(self.io, sock)) return error.NotLoaded;

    self.lock.lockUncancelable(self.io);
    if (self.first) |first| switch (first) {
        .live => |first_sock| if (std.mem.eql(u8, first_sock, sock)) {
            self.first = null;
        },
        .spawned => {},
    };
    self.lock.unlock(self.io);

    on_disconnect(ctx, sid);
    try stopLiveSocket(self.gpa, self.io, sock);
    const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + 5_000;
    while (Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms) {
        if (!socketAccepts(self.io, sock)) break;
        self.io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    if (socketAccepts(self.io, sock)) return error.Failed;
    self.changed.set(self.io);
}

fn stopLiveSocket(gpa: Allocator, io: Io, socket_path: []const u8) error{ NotLoaded, Failed }!void {
    const address = runtime.unixAddress(socket_path) catch return error.NotLoaded;
    const stream = address.connect(io) catch return error.NotLoaded;
    defer stream.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    wire.writeRequest(&writer.interface, .{ .id = 1, .method = .{ .attach = .{ .name = "web" } } }) catch
        return error.Failed;
    writer.interface.flush() catch return error.Failed;

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(1024 * 1024)) catch
            return error.Failed;
        _ = reader.interface.takeByte() catch return error.Failed;
        if (responseId(gpa, line.written()) == 1) break;
    }

    wire.writeRequest(&writer.interface, .{ .id = 2, .method = .stop }) catch return error.Failed;
    writer.interface.flush() catch return error.Failed;
    while (true) {
        line.clearRetainingCapacity();
        _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(64 * 1024)) catch break;
        _ = reader.interface.takeByte() catch break;
        if (responseId(gpa, line.written()) == 2) break;
    }
}

fn responseId(gpa: Allocator, raw: []const u8) ?u64 {
    const Envelope = struct { id: ?u64 = null };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(
        Envelope,
        arena_state.allocator(),
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    return parsed.id;
}

pub fn settleSession(self: *Cores, sock_path: []const u8, sid: []const u8, was_spawned: bool) Settle {
    if (!was_spawned) return settleLive(self.io, sock_path, 2_000);
    const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + 10_000;
    while (Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms) {
        if (sid.len > 0 and self.findSpawned(sid) == null) return .end;
        if (socketAccepts(self.io, sock_path)) return .restart;
        self.io.sleep(.fromMilliseconds(100), .awake) catch return .end;
    }
    return .end;
}

pub const DeleteError = error{ NotFound, Busy, Failed, OutOfMemory };

/// Deletes the saved session `sid` from disk when no live core holds it.
pub fn deleteSession(self: *Cores, arena: Allocator, sid: []const u8) DeleteError!void {
    self.open_lock.lockUncancelable(self.io);
    defer self.open_lock.unlock(self.io);

    if (!session_dirs.validSessionId(sid)) return error.NotFound;
    if (self.findSpawned(sid) != null) return error.Busy;
    const sock = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    if (socketAccepts(self.io, sock)) return error.Busy;

    const root = self.sessions_root orelse return error.NotFound;
    session_dirs.deleteSession(self.io, root, sid) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.Busy => return error.Busy,
        error.AccessDenied, error.Unexpected => return error.Failed,
    };
}

fn openDefault(self: *Cores, arena: Allocator) OpenError!?[]const u8 {
    const first = self.first orelse {
        const entries = self.collectSessions(arena, true, "") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        for (entries) |entry| {
            if (entry.live != null) return entry.id;
        }
        return null;
    };
    return switch (first) {
        .spawned => |core| {
            _ = core.socketPath(arena, self.runtime_parent, 10_000) catch return error.Unavailable;
            return core.currentId(arena) orelse error.Unavailable;
        },
        .live => |path| {
            const info = session_list.probeSocket(self.gpa, self.io, path) orelse return error.Unavailable;
            defer info.deinit(self.gpa);
            if (info.id.len == 0) return error.Unavailable;
            return try arena.dupe(u8, info.id);
        },
    };
}

pub const SessionJson = struct {
    id: []const u8,
    cwd: []const u8,
    project: []const u8,
    mtime_ms: i64,
    preview: []const u8,
    title: []const u8,
    locked: bool,
    live: ?Live.State,
    activity: ?[]const u8,
    older_core: bool,
};

pub fn listSessionsJson(self: *Cores, arena: Allocator, show_all: bool, cwd: []const u8) ![]const u8 {
    const entries = try self.collectSessions(arena, show_all, cwd);
    var out: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.write(entries);
    return out.written();
}

pub fn liveStatusJson(self: *Cores, arena: Allocator) ![]const u8 {
    const live_cores = try runtime.liveCores(arena, self.io, self.runtime_parent);
    var out: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    for (live_cores) |core| {
        const info = session_list.probeSocket(self.gpa, self.io, core.socket) orelse continue;
        defer info.deinit(self.gpa);
        if (info.id.len == 0) continue;
        const st = liveStateAndActivity(info.status);
        try jw.objectField(info.id);
        try jw.write(st);
    }
    try jw.endObject();
    return out.written();
}

fn collectSessions(self: *Cores, arena: Allocator, show_all: bool, cwd: []const u8) ![]SessionJson {
    var by_id: std.array_hash_map.String(SessionJson) = .empty;

    if (self.sessions_root) |root| {
        const saved = try session_dirs.list(self.gpa, self.io, root, null);
        defer session_dirs.freeSummaries(self.gpa, saved);
        for (saved) |summary| {
            const id = try arena.dupe(u8, summary.id);
            try by_id.put(arena, id, .{
                .id = id,
                .cwd = try arena.dupe(u8, summary.cwd),
                .project = "",
                .mtime_ms = summary.mtime_ms,
                .preview = try arena.dupe(u8, summary.preview),
                .title = try arena.dupe(u8, summary.title),
                .locked = summary.locked,
                .live = null,
                .activity = null,
                .older_core = false,
            });
        }
    }

    const now_ms = Io.Clock.real.now(self.io).toMilliseconds();
    const live_cores = try runtime.liveCores(arena, self.io, self.runtime_parent);
    for (live_cores) |core| {
        const info = session_list.probeSocket(self.gpa, self.io, core.socket) orelse continue;
        defer info.deinit(self.gpa);
        if (info.id.len == 0) continue;
        const st = liveStateAndActivity(info.status);
        const activity: ?[]const u8 = if (st.activity) |a| try arena.dupe(u8, a) else null;

        if (by_id.getPtr(info.id)) |entry| {
            entry.live = st.state;
            entry.activity = activity;
            if (entry.preview.len == 0 and info.preview.len > 0) entry.preview = try arena.dupe(u8, info.preview);
            entry.title = try arena.dupe(u8, info.title);
            if (entry.cwd.len == 0 and info.cwd.len > 0) entry.cwd = try arena.dupe(u8, info.cwd);
        } else {
            const id = try arena.dupe(u8, info.id);
            try by_id.put(arena, id, .{
                .id = id,
                .cwd = try arena.dupe(u8, info.cwd),
                .project = "",
                .mtime_ms = now_ms,
                .preview = try arena.dupe(u8, info.preview),
                .title = try arena.dupe(u8, info.title),
                .locked = false,
                .live = st.state,
                .activity = activity,
                .older_core = false,
            });
        }
    }

    var project_cache: std.StringHashMapUnmanaged([]const u8) = .empty;
    var result: std.ArrayList(SessionJson) = .empty;
    for (by_id.values()) |raw| {
        var entry = raw;
        if (!show_all and cwd.len > 0 and !std.mem.eql(u8, entry.cwd, cwd)) continue;
        const gop = try project_cache.getOrPut(arena, entry.cwd);
        if (!gop.found_existing) {
            gop.value_ptr.* = try projectRoot(arena, self.io, entry.cwd);
        }
        entry.project = gop.value_ptr.*;
        entry.older_core = entry.locked and entry.live == null;
        try result.append(arena, entry);
    }
    std.mem.sort(SessionJson, result.items, {}, sessionNewer);
    return result.items;
}

fn sessionNewer(_: void, a: SessionJson, b: SessionJson) bool {
    if (a.mtime_ms != b.mtime_ms) return a.mtime_ms > b.mtime_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

/// A live session's state and what it is doing, as `/status` reports it.
pub const Live = struct {
    state: State,
    activity: ?[]const u8,

    pub const State = enum { working, idle, blocked, @"error" };
};

fn blockedActivity(reason: protocol.Status.Reason) []const u8 {
    return switch (reason) {
        .permission => "Waiting for permission",
        .question => "Waiting for answer",
        .auth => "Waiting for login",
    };
}

fn liveStateAndActivity(status: protocol.Status) Live {
    const activity: ?[]const u8 = if (status.activity) |act| act.text else null;
    if (status.blocked) |reason| return .{ .state = .blocked, .activity = blockedActivity(reason) };
    if (status.run != null) return .{ .state = .working, .activity = activity };
    if (status.failure) |failure| return .{ .state = .@"error", .activity = failure };
    return .{ .state = .idle, .activity = null };
}

pub fn socketAccepts(io: Io, path: []const u8) bool {
    const addr = runtime.unixAddress(path) catch return false;
    const stream = addr.connect(io) catch return false;
    stream.close(io);
    return true;
}

fn liveAlive(io: Io, sock_path: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (Io.Dir.path.dirname(sock_path)) |dir| {
        if (std.mem.print(&path_buf, "{s}/pid", .{dir})) |pid_path| {
            var pid_buf: [32]u8 = undefined;
            if (Io.Dir.cwd().readFile(io, pid_path, &pid_buf)) |text| {
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (std.fmt.parseInt(std.c.pid_t, trimmed, 10)) |pid| {
                    if (pid > 0) return std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0;
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }
    return socketAccepts(io, sock_path);
}

pub fn settleLive(io: Io, path: []const u8, timeout_ms: u64) Settle {
    const deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
    while (Io.Clock.awake.now(io).toMilliseconds() < deadline_ms) {
        if (socketAccepts(io, path)) return .restart;
        io.sleep(.fromMilliseconds(100), .awake) catch return .end;
    }
    return .end;
}

fn withoutSessionArgs(gpa: Allocator, args: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var skip = false;
    for (args) |arg| {
        if (skip) {
            skip = false;
        } else if (std.mem.eql(u8, arg, "--session")) {
            skip = true;
        } else if (!std.mem.eql(u8, arg, "--continue") and !std.mem.eql(u8, arg, "-c")) {
            try out.append(gpa, arg);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Resolves the project root for `dir`: the main checkout of its jj repository
/// or git worktree, or `dir` itself outside a repository.
pub fn projectRoot(arena: Allocator, io: Io, dir: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return "";
    var at = std.mem.trimEnd(u8, dir, "/");
    if (at.len == 0) at = "/";

    for (0..256) |_| {
        if (try jjRoot(arena, io, at)) |root| return root;
        if (try gitRoot(arena, io, at)) |root| return root;
        const parent = Io.Dir.path.dirname(at) orelse return dir;
        if (std.mem.eql(u8, parent, at)) return dir;
        at = parent;
    }
    return dir;
}

fn jjRoot(arena: Allocator, io: Io, at: []const u8) Allocator.Error!?[]const u8 {
    const jj_dir = try Io.Dir.path.join(arena, &.{ at, ".jj" });
    const jj_stat = Io.Dir.cwd().statFile(io, jj_dir, .{}) catch return null;
    if (jj_stat.kind != .directory) return null;

    const repo_path = try Io.Dir.path.join(arena, &.{ jj_dir, "repo" });
    const repo_stat = Io.Dir.cwd().statFile(io, repo_path, .{}) catch return at;
    if (repo_stat.kind != .file) return at;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, repo_path, &buf) catch return at;
    const target = std.mem.trimEnd(u8, raw, " \t\r\n");
    if (target.len == 0) return at;
    return try Io.Dir.path.resolveAlloc(arena, &.{ jj_dir, target, "..", ".." });
}

fn gitRoot(arena: Allocator, io: Io, at: []const u8) Allocator.Error!?[]const u8 {
    const git_path = try Io.Dir.path.join(arena, &.{ at, ".git" });
    const git_stat = Io.Dir.cwd().statFile(io, git_path, .{}) catch return null;
    if (git_stat.kind == .directory) return at;
    if (git_stat.kind != .file) return null;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const raw_file = Io.Dir.cwd().readFile(io, git_path, &buf) catch return at;
    const first_line = std.mem.sliceTo(raw_file, '\n');
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, first_line, prefix)) return at;
    const raw_gitdir = std.mem.trim(u8, first_line[prefix.len..], " \t\r");
    if (raw_gitdir.len == 0) return at;

    const gitdir = try Io.Dir.path.resolveAlloc(arena, &.{ at, raw_gitdir });
    const commondir_path = try Io.Dir.path.join(arena, &.{ gitdir, "commondir" });
    const common_stat = Io.Dir.cwd().statFile(io, commondir_path, .{}) catch return at;
    if (common_stat.kind != .file) return at;

    var common_buf: [std.fs.max_path_bytes]u8 = undefined;
    const raw_common_file = Io.Dir.cwd().readFile(io, commondir_path, &common_buf) catch return at;
    const raw_common = std.mem.trimEnd(u8, raw_common_file, " \t\r\n");
    if (raw_common.len == 0) return at;

    const common = try Io.Dir.path.resolveAlloc(arena, &.{ gitdir, raw_common });
    if (std.mem.eql(u8, Io.Dir.path.basename(common), ".git")) {
        return Io.Dir.path.dirname(common) orelse common;
    }
    return common;
}

const testing = std.testing;
const helpers = @import("../testing.zig");

test "web: liveStateAndActivity reports blocked reasons ahead of stale activity" {
    const question = liveStateAndActivity(.{
        .run = .{ .started_ms = 1 },
        .activity = .{ .text = "Reading" },
        .blocked = .question,
    });
    try testing.expectEqual(.blocked, question.state);
    try testing.expectEqualStrings("Waiting for answer", question.activity.?);

    const permission = liveStateAndActivity(.{
        .run = .{ .started_ms = 1 },
        .blocked = .permission,
    });
    try testing.expectEqual(.blocked, permission.state);
    try testing.expectEqualStrings("Waiting for permission", permission.activity.?);
}

test "web: projectRoot resolves jj workspaces, git worktrees, subdirectories, and non-repos" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Non-repo directory falls back to itself.
    try tmp.dir.createDirPath(io, "plain/sub");
    const plain = try Io.Dir.path.join(arena, &.{ tmp.path(), "plain/sub" });
    try testing.expectEqualStrings(plain, try projectRoot(arena, io, plain));

    // jj main checkout, nested subdirectory, nested workspace, deleted nested workspace, and sibling workspace.
    try tmp.dir.createDirPath(io, "jj-main/.jj/repo");
    try tmp.dir.createDirPath(io, "jj-main/src/deep");
    try tmp.dir.createDirPath(io, "jj-main/.workspaces/feat/.jj");
    try tmp.dir.writeFile(io, .{
        .sub_path = "jj-main/.workspaces/feat/.jj/repo",
        .data = "../../../.jj/repo\n",
    });
    try tmp.dir.createDirPath(io, "jj-sibling/.jj");
    try tmp.dir.writeFile(io, .{
        .sub_path = "jj-sibling/.jj/repo",
        .data = "../../jj-main/.jj/repo",
    });

    const jj_main = try Io.Dir.path.join(arena, &.{ tmp.path(), "jj-main" });
    const jj_deep = try Io.Dir.path.join(arena, &.{ tmp.path(), "jj-main/src/deep" });
    const jj_ws = try Io.Dir.path.join(arena, &.{ tmp.path(), "jj-main/.workspaces/feat" });
    const jj_deleted_ws = try Io.Dir.path.join(arena, &.{ tmp.path(), "jj-main/.workspaces/gone" });
    const jj_sib = try Io.Dir.path.join(arena, &.{ tmp.path(), "jj-sibling" });

    try testing.expectEqualStrings(jj_main, try projectRoot(arena, io, jj_main));
    try testing.expectEqualStrings(jj_main, try projectRoot(arena, io, jj_deep));
    try testing.expectEqualStrings(jj_main, try projectRoot(arena, io, jj_ws));
    try testing.expectEqualStrings(jj_main, try projectRoot(arena, io, jj_deleted_ws));
    try testing.expectEqualStrings(jj_main, try projectRoot(arena, io, jj_sib));

    // git main checkout, worktree with commondir, and bare repo worktree.
    try tmp.dir.createDirPath(io, "git-main/.git/worktrees/wt1");
    try tmp.dir.writeFile(io, .{
        .sub_path = "git-main/.git/worktrees/wt1/commondir",
        .data = "../..\n",
    });
    try tmp.dir.createDirPath(io, "git-wt1");
    const wt1_gitdir = try arena.print("gitdir: {s}/git-main/.git/worktrees/wt1\n", .{tmp.path()});
    try tmp.dir.writeFile(io, .{
        .sub_path = "git-wt1/.git",
        .data = wt1_gitdir,
    });

    try tmp.dir.createDirPath(io, "bare.git/worktrees/wt2");
    try tmp.dir.writeFile(io, .{
        .sub_path = "bare.git/worktrees/wt2/commondir",
        .data = "../..\n",
    });
    try tmp.dir.createDirPath(io, "bare-wt2");
    const wt2_gitdir = try arena.print("gitdir: {s}/bare.git/worktrees/wt2\n", .{tmp.path()});
    try tmp.dir.writeFile(io, .{
        .sub_path = "bare-wt2/.git",
        .data = wt2_gitdir,
    });

    const git_main = try Io.Dir.path.join(arena, &.{ tmp.path(), "git-main" });
    const git_wt1 = try Io.Dir.path.join(arena, &.{ tmp.path(), "git-wt1" });
    const bare_repo = try Io.Dir.path.join(arena, &.{ tmp.path(), "bare.git" });
    const bare_wt2 = try Io.Dir.path.join(arena, &.{ tmp.path(), "bare-wt2" });

    try testing.expectEqualStrings(git_main, try projectRoot(arena, io, git_main));
    try testing.expectEqualStrings(git_main, try projectRoot(arena, io, git_wt1));
    try testing.expectEqualStrings(bare_repo, try projectRoot(arena, io, bare_wt2));
}

test "SpawnedCore.start cleans up across tripwire failure points" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    var changed: Io.Event = .unset;

    defer SpawnedCore.start_tw.reset();
    for (std.meta.tags(SpawnedCore.start_tw.FailPoint)) |point| {
        const expected: SpawnedCore.start_tw.Error = switch (point) {
            .spawn_child => error.OutOfMemory,
            .spawn_reader => error.ConcurrencyUnavailable,
        };
        SpawnedCore.start_tw.errorAlways(point, expected);
        try testing.expectError(
            expected,
            SpawnedCore.start(testing.allocator, io, &.{"/bin/cat"}, null, &env, &changed),
        );
        try SpawnedCore.start_tw.end(.reset);
    }
}

const fake_core_script =
    \\#!/bin/sh
    \\n=0
    \\while IFS= read -r _line; do
    \\  n=$((n+1))
    \\  printf '{"id":%d,"result":{"id":"s1","cwd":"","preview":"","status":{}}}\n' "$n"
    \\done
    \\
;

test "SpawnedCore.socketPath preserves previous id on dupe failure" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "s1");
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "s1", "sock" });
    const addr = try runtime.unixAddress(sock_path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    const script_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "fake-core.sh" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-core.sh",
        .data = fake_core_script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });

    var env: std.process.Environ.Map = .init(arena);
    var changed: Io.Event = .unset;
    const core = try SpawnedCore.start(testing.allocator, io, &.{script_path}, null, &env, &changed);
    defer _ = core.closeAndDestroy();

    _ = try core.socketPath(arena, tmp.path(), 5_000);
    defer SpawnedCore.socket_path_tw.reset();
    SpawnedCore.socket_path_tw.errorAlways(.dupe_id, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, core.socketPath(arena, tmp.path(), 5_000));
    try SpawnedCore.socket_path_tw.end(.reset);
    try testing.expectEqualStrings("s1", core.currentId(arena).?);
}

test "Cores.startCore cleans up spawned core when started.append fails" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "s1");
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "s1", "sock" });
    const addr = try runtime.unixAddress(sock_path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    const script_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "fake-core.sh" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-core.sh",
        .data = fake_core_script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, script_path, &.{}, tmp.path(), null);
    defer _ = cores.close();

    defer start_core_tw.reset();
    start_core_tw.errorAlways(.append_started, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, cores.startCore(&.{}, null));
    try start_core_tw.end(.reset);
    try testing.expect(!cores.running());
}

/// Answers the attach and the stop request of one client on `server`.
fn serveStop(io: Io, server: *Io.net.Server, stopped: *bool) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    for ([_]protocol.Response.Outcome{
        .{ .result = .{ .attach = .{ .session = .{ .model = "", .cwd = "/" } } } },
        .{ .result = .stop },
    }, 1..) |outcome, id| {
        _ = try reader.interface.takeDelimiterInclusive('\n');
        try wire.writeMessage(&writer.interface, .{ .response = .{ .id = @intCast(id), .outcome = outcome } });
        try writer.interface.flush();
    }
    stopped.* = true;
}

fn checkStopLiveSocket(io: Io, dir: []const u8) !void {
    var buffer: [Io.net.UnixAddress.max_len]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/sock", .{dir});
    var server = try (try runtime.unixAddress(path)).listen(io, .{});
    defer server.deinit(io);
    var stopped = false;
    var serving = try io.concurrent(serveStop, .{ io, &server, &stopped });
    defer serving.cancel(io) catch {};

    try stopLiveSocket(testing.allocator, io, path);
    try serving.await(io);
    try testing.expect(stopped);
}

test "stopping a live core sends attach and stop and waits for both responses" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkStopLiveSocket);
}

//! Tracks Jig cores served by the web UI proxy: spawned `jig serve --stdio`
//! cores and live cores discovered from runtime sockets.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const tripwire = @import("../base/tripwire.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");

const stop_timeout_ms = 5_000;

pub const Settle = enum { restart, end };

pub const Target = union(enum) {
    spawned: []const u8,
    live: []const u8,

    pub fn socketPath(self: Target, io: Io) ![]const u8 {
        return switch (self) {
            .spawned => |path| path,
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
    stdin: Locked(?Io.File),
    stdout: Io.File,
    state: Locked(State) = .init(.{}),
    keep_fds: std.atomic.Value(bool) = .init(false),
    changed: *Io.Event,
    reader_task: ?Io.Future(void) = null,

    const State = struct {
        next_id: u32 = 1,
        query: Query = .idle,
        ended: bool = false,
        id: ?[]u8 = null,

        const Query = union(enum) {
            idle,
            pending: u32,
            resolved: struct { id: u32, session: []u8 },

            fn clear(self: *Query, gpa: Allocator) void {
                if (self.* == .resolved) gpa.free(self.resolved.session);
                self.* = .idle;
            }
        };

        fn deinit(self: *State, gpa: Allocator) void {
            if (self.id) |sid| gpa.free(sid);
            self.query.clear(gpa);
            self.* = undefined;
        }
    };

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
            .stdin = .init(stdin),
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
            .stdin = .init(stdin_file),
            .stdout = stdout_file,
            .changed = changed,
            .state = .init(.{ .id = owned_id }),
        };
        self.reader_task = try io.concurrent(readLoop, .{self});
        return self;
    }

    fn readLoop(self: *SpawnedCore) void {
        defer {
            if (!self.keep_fds.load(.acquire)) {
                self.stdout.close(self.io);
                {
                    const guard = self.state.lock(self.io);
                    defer guard.unlock(self.io);
                    guard.value.ended = true;
                    guard.broadcast(self.io);
                }
                self.changed.set(self.io);
            }
        }
        var buf: [4096]u8 = undefined;
        var reader = self.stdout.readerStreaming(self.io, &buf);
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();

        while (wire.readLine(&reader.interface, &line, wire.max_line_bytes) catch null) |text| {
            self.handleStdoutLine(text);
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
                .status => |s| s.session,
                else => return,
            },
            .err => return,
        };
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.query == .pending and guard.value.query.pending == resp.id and info.id.len > 0) {
            const copy = self.gpa.dupe(u8, info.id) catch return;
            guard.value.query = .{ .resolved = .{ .id = resp.id, .session = copy } };
            guard.broadcast(self.io);
        }
    }

    fn statusMethod(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
        return .status;
    }

    fn queryStatusId(self: *SpawnedCore, arena: Allocator, timeout_ms: u64) ?[]const u8 {
        const req_id = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.ended) return null;
            const id = guard.value.next_id;
            guard.value.next_id += 1;
            guard.value.query.clear(self.gpa);
            guard.value.query = .{ .pending = id };
            break :blk id;
        };

        if (!self.writeStatusRequest(req_id)) {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.query == .pending and guard.value.query.pending == req_id) {
                guard.value.query = .idle;
                guard.broadcast(self.io);
            }
            return null;
        }

        const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        while (!guard.value.ended and guard.value.query == .pending and guard.value.query.pending == req_id) {
            const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) break;
            const remaining_ms: u64 = @intCast(deadline_ms - now_ms);
            guard.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(@intCast(remaining_ms)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => break,
            };
        }
        return switch (guard.value.query) {
            .resolved => |resolved| blk: {
                if (resolved.id != req_id) break :blk null;
                defer guard.value.query.clear(self.gpa);
                break :blk arena.dupe(u8, resolved.session) catch null;
            },
            .pending => |id| blk: {
                if (id == req_id) guard.value.query = .idle;
                break :blk null;
            },
            .idle => null,
        };
    }

    fn writeStatusRequest(self: *SpawnedCore, req_id: u32) bool {
        const guard = self.stdin.lock(self.io);
        defer guard.unlock(self.io);
        const stdin = guard.value.* orelse return false;
        var buf: [128]u8 = undefined;
        var writer = stdin.writerStreaming(self.io, &buf);
        wire.writeRequest(&writer.interface, .{ .id = req_id, .method = .{ .status = .{} } }) catch return false;
        writer.interface.flush() catch return false;
        return true;
    }

    /// Waits until the spawned core reports a session id and accepts connections on its socket.
    pub fn socketPath(self: *SpawnedCore, arena: Allocator, runtime_parent: []const u8, timeout_ms: u64) ![]const u8 {
        const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
        while (self.isRunning() and Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms) {
            if (self.queryStatusId(arena, 1000)) |sid| {
                const path = try Io.Dir.path.join(arena, &.{ runtime_parent, sid, "sock" });
                if (socketAccepts(self.io, path)) {
                    const guard = self.state.lock(self.io);
                    defer guard.unlock(self.io);
                    try socket_path_tw.check(.dupe_id);
                    const copy = try self.gpa.dupe(u8, sid);
                    if (guard.value.id) |old| self.gpa.free(old);
                    guard.value.id = copy;
                    return path;
                }
            }
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.ended) break;
            guard.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(50),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        return error.Unavailable;
    }

    pub fn currentId(self: *SpawnedCore, arena: Allocator) ?[]const u8 {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const sid = guard.value.id orelse return null;
        return arena.dupe(u8, sid) catch null;
    }

    pub fn isRunning(self: *SpawnedCore) bool {
        return !self.state.load(self.io).ended;
    }

    pub fn closeAndDestroy(self: *SpawnedCore) u8 {
        if (self.stdin.swap(self.io, null)) |stdin| {
            stdin.close(self.io);
        }

        const timed_out = wait: {
            const deadline_ms = Io.Clock.awake.now(self.io).toMilliseconds() + 5_000;
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            while (!guard.value.ended) {
                const now_ms = Io.Clock.awake.now(self.io).toMilliseconds();
                if (now_ms >= deadline_ms) break :wait true;
                const remaining_ms: u64 = @intCast(deadline_ms - now_ms);
                guard.waitTimeout(self.io, .{ .duration = .{
                    .raw = .fromMilliseconds(@intCast(remaining_ms)),
                    .clock = .awake,
                } }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => break :wait true,
                };
            }
            break :wait false;
        };
        if (timed_out) self.process.kill(self.io);
        if (self.reader_task) |*task| task.await(self.io);
        const code: u8 = if (self.process.id != null)
            termCode(self.process.wait(self.io) catch std.process.Child.Term{ .exited = 1 })
        else
            0;

        self.state.inner.deinit(self.gpa);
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

const CoresState = struct {
    first: ?First = null,
    started: std.ArrayList(*SpawnedCore) = .empty,
};

const Cores = @This();

gpa: Allocator,
io: Io,
env: *const std.process.Environ.Map,
jig_exe: []const u8,
base_args: []const []const u8,
runtime_parent: []const u8,
sessions_root: ?[]const u8,
state: Locked(CoresState) = .init(.{}),
// lint-ignore: J012 -- serializes core startup per session
open_lock: Locked(void) = .init({}),
summary_cache: Locked(session_dirs.SummaryCache) = .init(.{}),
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

fn takeAll(self: *Cores) std.ArrayList(*SpawnedCore) {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.first = null;
    const list = guard.value.started;
    guard.value.started = .empty;
    return list;
}

pub fn close(self: *Cores) u8 {
    const gpa = self.gpa;
    var list = self.takeAll();
    defer list.deinit(gpa);

    var first_code: u8 = 0;
    for (list.items, 0..) |core, i| {
        const code = core.closeAndDestroy();
        if (i == 0) first_code = code;
    }
    self.summary_cache.inner.deinit(gpa);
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
    var list = self.takeAll();
    defer list.deinit(gpa);

    var kept: std.ArrayList(KeptCore) = .empty;
    var files: std.ArrayList(Io.File) = .empty;
    errdefer for (files.items) |file| file.close(self.io);

    for (list.items) |core| {
        if (!core.isRunning() or core.stdin.inner == null) {
            _ = core.closeAndDestroy();
            continue;
        }
        core.keep_fds.store(true, .release);
        if (core.reader_task) |*task| task.cancel(self.io);
        if (!core.isRunning()) {
            core.keep_fds.store(false, .release);
            _ = core.closeAndDestroy();
            continue;
        }
        const stdin_file = core.stdin.inner.?;
        const stdout_file = core.stdout;
        const pid: u32 = if (core.process.id) |id| std.math.cast(u32, id) orelse 0 else 0;
        const sid = if (core.state.inner.id) |s| try arena.dupe(u8, s) else "";
        try kept.append(arena, .{
            .pid = pid,
            .stdin = stdin_file.handle,
            .stdout = stdout_file.handle,
            .id = sid,
        });
        try files.append(arena, stdin_file);
        try files.append(arena, stdout_file);
        core.state.inner.deinit(gpa);
        core.* = undefined;
        gpa.destroy(core);
    }

    self.summary_cache.inner.deinit(gpa);
    gpa.free(self.base_args);
    self.* = undefined;
    return .{ .cores = kept.items, .files = files.items };
}

pub fn adoptCore(self: *Cores, kept: KeptCore) !*SpawnedCore {
    const core = try SpawnedCore.adopt(self.gpa, self.io, kept, &self.changed);
    errdefer _ = core.closeAndDestroy();
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    try guard.value.started.append(self.gpa, core);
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
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    try start_core_tw.check(.append_started);
    try guard.value.started.append(self.gpa, core);
    return core;
}

/// Sets the primary target core or live socket path. Callers must keep any `.live`
/// slice valid for the lifetime of `Cores`.
pub fn setFirst(self: *Cores, value: ?First) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.first = value;
}

pub fn hasFirst(self: *Cores) bool {
    return self.firstSnapshot() != null;
}

fn firstSnapshot(self: *Cores) ?First {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.first;
}

fn anyRunning(cores: []const *SpawnedCore) bool {
    for (cores) |core| {
        if (core.isRunning()) return true;
    }
    return false;
}

fn running(self: *Cores) bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return anyRunning(guard.value.started.items);
}

pub fn shouldExit(
    self: *Cores,
    ctx: *anyopaque,
    has_clients: *const fn (*anyopaque) bool,
) bool {
    const live_path: []const u8 = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const first = guard.value.first orelse return false;
        if (anyRunning(guard.value.started.items)) return false;
        break :blk switch (first) {
            .spawned => return true,
            .live => |path| path,
        };
    };
    if (has_clients(ctx) or liveAlive(self.io, live_path)) return false;
    if (has_clients(ctx)) return false;
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const first = guard.value.first orelse return false;
    if (anyRunning(guard.value.started.items)) return false;
    return switch (first) {
        .live => |path| std.mem.eql(u8, path, live_path),
        .spawned => false,
    };
}

pub fn findSpawned(self: *Cores, sid: []const u8) ?*SpawnedCore {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    for (guard.value.started.items) |core| {
        const matches = blk: {
            const state_guard = core.state.lock(self.io);
            defer state_guard.unlock(self.io);
            if (state_guard.value.ended) break :blk false;
            break :blk if (state_guard.value.id) |id| std.mem.eql(u8, id, sid) else false;
        };
        if (matches) return core;
    }
    return null;
}

pub const ResolveError = error{ NotFound, Unavailable, OutOfMemory };

pub fn resolveTarget(self: *Cores, arena: Allocator, sid: []const u8) ResolveError!?Target {
    const open_guard = self.open_lock.lock(self.io);
    defer open_guard.unlock(self.io);

    if (sid.len == 0) {
        const first = self.firstSnapshot() orelse return null;
        return switch (first) {
            .spawned => |core| blk: {
                const path = core.socketPath(arena, self.runtime_parent, 10_000) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Unavailable,
                };
                break :blk .{ .spawned = path };
            },
            .live => |path| .{ .live = path },
        };
    }
    if (!session_dirs.validSessionId(sid)) return error.NotFound;
    if (self.findSpawned(sid)) |core| {
        const path = core.socketPath(arena, self.runtime_parent, 10_000) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unavailable,
        };
        return .{ .spawned = path };
    }
    const path = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    return .{ .live = path };
}

pub const OpenError = error{ NotFound, Unavailable, OutOfMemory };

/// Ensures a core is running `sid` (or picks a default session when `sid` is empty).
/// Returns null when no live session exists and no target core is attached.
pub fn openSession(self: *Cores, arena: Allocator, sid: []const u8, cwd: ?[]const u8) OpenError!?[]const u8 {
    const open_guard = self.open_lock.lock(self.io);
    defer open_guard.unlock(self.io);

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
        if (!std.mem.eql(u8, entry.id, sid)) continue;
        if (entry.live != null) return sid;
        if (entry.older_core) {
            if (settleLive(self.io, sock, 2_000) == .restart) return sid;
            return error.Unavailable;
        }
    }
    if (socketAccepts(self.io, sock)) return sid;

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
    const open_guard = self.open_lock.lock(self.io);
    defer open_guard.unlock(self.io);

    if (!session_dirs.validSessionId(sid)) return error.NotFound;

    var stopped = false;
    while (self.takeStarted(sid)) |core| {
        if (!stopped) on_disconnect(ctx, sid);
        stopped = true;
        _ = core.closeAndDestroy();
    }
    if (stopped) {
        self.changed.set(self.io);
        return;
    }

    const sock = try Io.Dir.path.join(arena, &.{ self.runtime_parent, sid, "sock" });
    if (!socketAccepts(self.io, sock)) return error.NotLoaded;

    {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.first) |first| switch (first) {
            .live => |first_sock| if (std.mem.eql(u8, first_sock, sock)) {
                guard.value.first = null;
            },
            .spawned => {},
        };
    }

    on_disconnect(ctx, sid);
    try stopLiveSocket(self.gpa, self.io, sock);
    const exited = runtime.waitForExit(self.io, sock, 5_000) catch false;
    if (!exited) return error.Failed;
    self.changed.set(self.io);
}

/// Removes a core of the session `sid` from the started cores. A session has
/// one core that runs and one for each earlier core that ended.
fn takeStarted(self: *Cores, sid: []const u8) ?*SpawnedCore {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    for (guard.value.started.items, 0..) |core, idx| {
        const matches = match: {
            const state_guard = core.state.lock(self.io);
            defer state_guard.unlock(self.io);
            break :match if (state_guard.value.id) |id| std.mem.eql(u8, id, sid) else false;
        };
        if (!matches) continue;
        const removed = guard.value.started.swapRemove(idx);
        if (guard.value.first) |first| switch (first) {
            .spawned => |first_core| if (first_core == removed) {
                guard.value.first = null;
            },
            .live => {},
        };
        return removed;
    }
    return null;
}

fn stopLiveSocket(gpa: Allocator, io: Io, socket_path: []const u8) error{ NotLoaded, Failed }!void {
    const result = runtime.request(gpa, io, socket_path, .stop, stop_timeout_ms) catch |err| return switch (err) {
        error.Unreachable => error.NotLoaded,
        error.Disconnected => {},
        else => error.Failed,
    };
    owned.deinit(gpa, result);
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
    const open_guard = self.open_lock.lock(self.io);
    defer open_guard.unlock(self.io);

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
    const first = self.firstSnapshot() orelse {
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
    vars: protocol.Json = .{},
    mtime_ms: i64,
    preview: []const u8,
    title: []const u8,
    locked: bool,
    live: ?Live.State,
    activity: ?[]const u8,
    jobs: u32,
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
    const live_cores = try runtime.candidateCores(arena, self.io, self.runtime_parent);
    var out: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    for (live_cores) |core| {
        const info = session_list.probeSocket(self.gpa, self.io, core.socket) orelse continue;
        defer info.deinit(self.gpa);
        if (info.id.len == 0) continue;
        const st = liveOf(info);
        try jw.objectField(info.id);
        try jw.write(st);
    }
    try jw.endObject();
    return out.written();
}

fn collectSessions(self: *Cores, arena: Allocator, show_all: bool, cwd: []const u8) ![]SessionJson {
    var by_id: std.array_hash_map.String(SessionJson) = .empty;
    var skip_ids: std.StringHashMapUnmanaged(void) = .empty;
    var skipped_mtimes: std.StringHashMapUnmanaged(i64) = .empty;

    const now_ms = Io.Clock.real.now(self.io).toMilliseconds();
    const live_cores = try runtime.candidateCores(arena, self.io, self.runtime_parent);
    for (live_cores) |core| {
        const status = session_list.probeStatus(self.gpa, self.io, core.socket, .{ .vars = true }) orelse continue;
        defer status.deinit(self.gpa);
        const info = status.session;
        if (info.id.len == 0) continue;
        const st = liveOf(info);
        const activity: ?[]const u8 = if (st.activity) |a| try arena.dupe(u8, a) else null;
        const live_vars: []const u8 = if (status.vars) |v|
            if (v.text.len > 0) try arena.dupe(u8, v.text) else ""
        else
            "";
        const id = try arena.dupe(u8, info.id);
        try by_id.put(arena, id, .{
            .id = id,
            .cwd = try arena.dupe(u8, info.cwd),
            .vars = .{ .text = live_vars },
            .mtime_ms = session_list.createdMs(id) orelse now_ms,
            .preview = try arena.dupe(u8, info.preview),
            .title = try arena.dupe(u8, info.title),
            .locked = false,
            .live = st.state,
            .activity = activity,
            .jobs = st.jobs,
            .older_core = false,
        });
        if (info.preview.len > 0 and info.cwd.len > 0) {
            try skip_ids.put(arena, id, {});
        }
    }

    if (self.sessions_root) |root| {
        const saved = blk: {
            const guard = self.summary_cache.lock(self.io);
            defer guard.unlock(self.io);
            break :blk try session_dirs.listWithOptions(self.gpa, self.io, root, null, .{
                .cache = guard.value,
                .skip_ids = &skip_ids,
                .skipped_mtimes = &skipped_mtimes,
                .skipped_mtimes_alloc = arena,
            });
        };
        defer session_dirs.freeSummaries(self.gpa, saved);
        for (saved) |summary| {
            if (by_id.getPtr(summary.id)) |entry| {
                entry.mtime_ms = summary.mtime_ms;
                entry.locked = summary.locked;
                if (entry.preview.len == 0 and summary.preview.len > 0) {
                    entry.preview = try arena.dupe(u8, summary.preview);
                }
                if (entry.cwd.len == 0 and summary.cwd.len > 0) {
                    entry.cwd = try arena.dupe(u8, summary.cwd);
                }
                if (entry.vars.text.len == 0 and summary.vars.len > 0) {
                    entry.vars = .{ .text = try arena.dupe(u8, summary.vars) };
                }
            } else {
                const id = try arena.dupe(u8, summary.id);
                try by_id.put(arena, id, .{
                    .id = id,
                    .cwd = try arena.dupe(u8, summary.cwd),
                    .vars = .{ .text = if (summary.vars.len > 0) try arena.dupe(u8, summary.vars) else "" },
                    .mtime_ms = summary.mtime_ms,
                    .preview = try arena.dupe(u8, summary.preview),
                    .title = try arena.dupe(u8, summary.title),
                    .locked = summary.locked,
                    .live = null,
                    .activity = null,
                    .jobs = 0,
                    .older_core = false,
                });
            }
        }
        var mtime_iter = skipped_mtimes.iterator();
        while (mtime_iter.next()) |item| {
            if (by_id.getPtr(item.key_ptr.*)) |entry| {
                entry.mtime_ms = item.value_ptr.*;
            }
        }
    }

    var result: std.ArrayList(SessionJson) = .empty;
    for (by_id.values()) |raw| {
        var entry = raw;
        if (!show_all and cwd.len > 0 and !std.mem.eql(u8, entry.cwd, cwd)) continue;
        entry.older_core = entry.locked and entry.live == null;
        try result.append(arena, entry);
    }
    std.sort.heap(SessionJson, result.items, {}, sessionNewer);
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
    /// Number of running background jobs.
    jobs: u32,

    pub const State = enum { working, idle, blocked, @"error" };
};

fn liveOf(info: protocol.SessionInfo) Live {
    const text: ?[]const u8 = if (info.activity.len > 0) info.activity else null;
    return switch (info.state) {
        .idle => .{ .state = .idle, .activity = null, .jobs = info.jobs },
        .running => .{ .state = .working, .activity = text, .jobs = info.jobs },
        .waiting => .{ .state = .blocked, .activity = text, .jobs = info.jobs },
        .failed => .{ .state = .@"error", .activity = text, .jobs = info.jobs },
    };
}

pub fn socketAccepts(io: Io, path: []const u8) bool {
    const addr = runtime.unixAddress(path) catch return false;
    const stream = addr.connect(io) catch return false;
    stream.close(io);
    return true;
}

fn liveAlive(io: Io, sock_path: []const u8) bool {
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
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

const testing = std.testing;

test "web: a live session shows its activity while it runs or waits, and its error after it fails" {
    const working = liveOf(.{ .state = .running, .activity = "Reading" });
    try testing.expectEqual(.working, working.state);
    try testing.expectEqualStrings("Reading", working.activity.?);

    const failed = liveOf(.{ .state = .failed, .activity = "upstream overloaded" });
    try testing.expectEqual(.@"error", failed.state);
    try testing.expectEqualStrings("upstream overloaded", failed.activity.?);

    const waiting = liveOf(.{ .state = .waiting, .activity = "Waiting for review" });
    try testing.expectEqual(.blocked, waiting.state);
    try testing.expectEqualStrings("Waiting for review", waiting.activity.?);
}

test "web: a live session shows how many background jobs run" {
    try testing.expectEqual(2, liveOf(.{ .state = .idle, .jobs = 2 }).jobs);
    try testing.expectEqual(1, liveOf(.{ .state = .running, .jobs = 1 }).jobs);
    try testing.expectEqual(0, liveOf(.{ .state = .idle }).jobs);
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
    \\  printf '{"id":%d,"result":{"session":{"id":"s1","cwd":"","preview":""}}}\n' "$n"
    \\done
    \\
;

test "SpawnedCore.socketPath preserves previous id on dupe failure" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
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

    var tmp: helpers.TempDir = try .init(io);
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

/// Answers the `stop` request of one client on `server`, or holds the
/// connection without an answer until canceled.
fn serveStop(io: Io, server: *Io.net.Server, answers: bool) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const line = try reader.interface.takeDelimiterInclusive('\n');
    const request = try wire.readRequest(testing.allocator, line);
    defer request.deinit(testing.allocator);
    if (!answers) return io.sleep(.fromSeconds(60), .awake);
    try testing.expectEqual(.stop, std.meta.activeTag(request.method));
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    try wire.writeMessage(&writer.interface, .{ .response = .{ .id = request.id, .outcome = .{ .result = .stop } } });
    try writer.interface.flush();
}

fn checkStopLiveSocket(io: Io, dir: []const u8) !void {
    var buffer: [Io.net.UnixAddress.max_len]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/sock", .{dir});
    var server = try (try runtime.unixAddress(path)).listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveStop, .{ io, &server, true });
    defer serving.cancel(io) catch {};

    try stopLiveSocket(testing.allocator, io, path);
    try serving.await(io);
}

test "a live core is stopped without an attach" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkStopLiveSocket);
}

test "stopping a live core that does not answer fails after a timeout" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    try Io.Dir.cwd().createDirPath(io, "run");
    var server = try (try runtime.unixAddress("run/sock")).listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveStop, .{ io, &server, false });
    defer serving.cancel(io) catch {};

    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Failed, stopLiveSocket(testing.allocator, io, "run/sock"));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 10_000);
}

const unsaved_id = "20260102T030405-0123abcd";

fn countStatusRequests(io: Io, server: *Io.net.Server, connections: *std.atomic.Value(usize)) !void {
    while (true) {
        const stream = try server.accept(io);
        defer stream.close(io);
        _ = connections.fetchAdd(1, .monotonic);
        var in_buffer: [256]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        _ = reader.interface.takeDelimiterInclusive('\n') catch continue;
        var out_buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);
        const outcome: protocol.Response.Outcome = .{ .result = .{ .status = .{ .session = .{ .id = unsaved_id } } } };
        try wire.writeMessage(&writer.interface, .{ .response = .{ .id = 0, .outcome = outcome } });
        try writer.interface.flush();
    }
}

test "a running session without a journal has a live status and is listed by its creation time" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const parent = tmp.path();
    const core_dir = try Io.Dir.path.join(arena, &.{ parent, "s1" });
    try Io.Dir.cwd().createDirPath(io, core_dir);
    const sock = try Io.Dir.path.join(arena, &.{ core_dir, "sock" });
    var server = try (try runtime.unixAddress(sock)).listen(io, .{});
    defer server.deinit(io);
    var connections: std.atomic.Value(usize) = .init(0);
    var serving = try io.concurrent(countStatusRequests, .{ io, &server, &connections });
    defer serving.cancel(io) catch {};

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, "/nonexistent/jig", &.{}, parent, parent);
    defer _ = cores.close();

    const status = try cores.liveStatusJson(arena);
    try testing.expectStringStartsWith(status, "{\"" ++ unsaved_id ++ "\":");
    try testing.expectEqual(1, connections.load(.monotonic));

    const sessions = try cores.collectSessions(arena, true, "");
    try testing.expectEqual(1, sessions.len);
    try testing.expectEqual(1_767_323_045_000, sessions[0].mtime_ms);
}

test "web: openSession waits for a restarting core holding the journal lock" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const rt = try Io.Dir.path.join(arena, &.{ tmp.path(), "rt" });
    const sessions_root = try Io.Dir.path.join(arena, &.{ tmp.path(), "sessions" });
    const work = try Io.Dir.path.join(arena, &.{ tmp.path(), "work" });
    try Io.Dir.cwd().createDirPath(io, rt);
    try Io.Dir.cwd().createDirPath(io, work);

    const sid = "20261207T145141-a7558ba6";
    const sdir = try session_dirs.openDir(io, sessions_root, work);
    defer sdir.close(io);
    const work_json = try std.json.Stringify.valueAlloc(arena, work, .{});
    const jdata = try arena.print(
        "{{\"type\":\"session\",\"version\":1,\"id\":\"{s}\",\"cwd\":{s},\"time\":10}}\n" ++
            "{{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":10,\"text\":\"hi\"}}\n",
        .{ sid, work_json },
    );
    try sdir.writeFile(io, .{ .sub_path = sid ++ ".jsonl", .data = jdata });

    const locked_file = try sdir.openFile(io, sid ++ ".jsonl", .{ .mode = .read_write, .lock = .exclusive });
    defer locked_file.close(io);

    const sock_dir = try Io.Dir.path.join(arena, &.{ rt, sid });
    try Io.Dir.cwd().createDirPath(io, sock_dir);
    const sock_path = try Io.Dir.path.join(arena, &.{ sock_dir, "sock" });

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, "/nonexistent/jig", &.{}, rt, sessions_root);
    defer _ = cores.close();

    var bound: Io.Event = .unset;
    const Binder = struct {
        fn run(io_inner: Io, path: []const u8, ready: *Io.Event) void {
            io_inner.sleep(.fromMilliseconds(150), .awake) catch return;
            var server = (runtime.unixAddress(path) catch return).listen(io_inner, .{}) catch return;
            defer server.deinit(io_inner);
            ready.set(io_inner);
            const stream = server.accept(io_inner) catch return;
            stream.close(io_inner);
        }
    };
    var binder = try io.concurrent(Binder.run, .{ io, sock_path, &bound });
    defer binder.cancel(io);

    const opened = try cores.openSession(arena, sid, null);
    try testing.expectEqualStrings(sid, opened.?);
    try testing.expect(bound.isSet());
}

test "a session that is locked while its core does not answer is unavailable" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sid = "20261207T145141-a7558ba6";
    try Io.Dir.cwd().createDirPath(io, "rt");
    try Io.Dir.cwd().createDirPath(io, "work");
    const sdir = try session_dirs.openDir(io, "sessions", "work");
    defer sdir.close(io);
    try sdir.writeFile(io, .{
        .sub_path = sid ++ ".jsonl",
        .data = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ sid ++ "\",\"cwd\":\"work\",\"time\":10}\n" ++
            "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":10,\"text\":\"hi\"}\n",
    });
    const locked = try sdir.openFile(io, sid ++ ".jsonl", .{ .mode = .read_write, .lock = .exclusive });
    defer locked.close(io);

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, "/nonexistent/jig", &.{}, "rt", "sessions");
    defer _ = cores.close();
    try testing.expectError(error.Unavailable, cores.openSession(arena, sid, null));
}

fn noopDisconnect(_: *anyopaque, _: []const u8) void {}

fn noClients(_: *anyopaque) bool {
    return false;
}

test "Cores: concurrent unloadSession and resolveTarget do not race" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sid = unsaved_id;
    const sock_dir = try Io.Dir.path.join(arena, &.{ tmp.path(), sid });
    try Io.Dir.cwd().createDirPath(io, sock_dir);
    const sock_path = try Io.Dir.path.join(arena, &.{ sock_dir, "sock" });
    var server = try (try runtime.unixAddress(sock_path)).listen(io, .{});
    var server_owned = true;
    defer if (server_owned) server.deinit(io);

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, "/nonexistent/jig", &.{}, tmp.path(), null);
    defer _ = cores.close();
    cores.setFirst(.{ .live = sock_path });

    var stopped = false;
    const StopServer = struct {
        fn run(io_inner: Io, srv_init: Io.net.Server, did_stop: *bool) void {
            var srv = srv_init;
            defer srv.deinit(io_inner);
            while (!did_stop.*) {
                const stream = srv.accept(io_inner) catch return;
                defer stream.close(io_inner);
                var in_buffer: [256]u8 = undefined;
                var reader = stream.reader(io_inner, &in_buffer);
                var out_buffer: [256]u8 = undefined;
                var writer = stream.writer(io_inner, &out_buffer);
                const line = reader.interface.takeDelimiterInclusive('\n') catch continue;
                const request = wire.readRequest(testing.allocator, line) catch return;
                defer request.deinit(testing.allocator);
                wire.writeMessage(
                    &writer.interface,
                    .{ .response = .{ .id = request.id, .outcome = .{ .result = .stop } } },
                ) catch return;
                writer.interface.flush() catch return;
                did_stop.* = true;
            }
        }
    };
    var serving = try io.concurrent(StopServer.run, .{ io, server, &stopped });
    server_owned = false;
    var serving_joined = false;
    defer if (!serving_joined) serving.cancel(io);

    var reader_started: Io.Event = .unset;
    var done: std.atomic.Value(bool) = .init(false);
    const Reader = struct {
        fn run(io_inner: Io, target_cores: *Cores, started: *Io.Event, stop_flag: *const std.atomic.Value(bool)) void {
            var reader_arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
            defer reader_arena.deinit();
            var client_ctx: u8 = 0;
            started.set(io_inner);
            while (!stop_flag.load(.acquire)) {
                _ = target_cores.resolveTarget(reader_arena.allocator(), "") catch return;
                _ = target_cores.shouldExit(&client_ctx, noClients);
                _ = reader_arena.reset(.retain_capacity);
            }
        }
    };
    var reader = try io.concurrent(Reader.run, .{ io, &cores, &reader_started, &done });
    var reader_joined = false;
    defer if (!reader_joined) {
        done.store(true, .release);
        reader.await(io);
    };

    reader_started.waitUncancelable(io);
    var ctx: u8 = 0;
    try cores.unloadSession(arena, sid, &ctx, noopDisconnect);
    done.store(true, .release);
    reader.await(io);
    reader_joined = true;
    serving.await(io);
    serving_joined = true;

    try testing.expect(stopped);
    try testing.expect((try cores.resolveTarget(arena, "")) == null);
}

test "Cores.shouldExit returns false after unloading the first spawned session" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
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

    const first_core = try cores.startCore(&.{}, null);
    cores.setFirst(.{ .spawned = first_core });
    var ctx: u8 = 0;
    try testing.expect(!cores.shouldExit(&ctx, noClients));

    try cores.unloadSession(arena, "s1", &ctx, noopDisconnect);
    try testing.expect(!cores.shouldExit(&ctx, noClients));
    try testing.expect((try cores.resolveTarget(arena, "")) == null);

    const exiting_core = try cores.startCore(&.{}, null);
    cores.setFirst(.{ .spawned = exiting_core });
    try testing.expect(!cores.shouldExit(&ctx, noClients));
    if (exiting_core.stdin.swap(io, null)) |stdin| {
        stdin.close(io);
    }
    const deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + 5_000;
    while (exiting_core.isRunning() and Io.Clock.awake.now(io).toMilliseconds() < deadline_ms) {
        cores.changed.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(50),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => break,
        };
        cores.changed.reset();
    }
    try testing.expect(!exiting_core.isRunning());
    try testing.expect(cores.shouldExit(&ctx, noClients));
}

test "unloading a session stops the core that replaced an ended one" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "s1");
    const addr = try runtime.unixAddress(try Io.Dir.path.join(arena, &.{ tmp.path(), "s1", "sock" }));
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-core.sh",
        .data = fake_core_script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const script_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "fake-core.sh" });

    var env: std.process.Environ.Map = .init(arena);
    var cores: Cores = undefined;
    try cores.init(testing.allocator, io, &env, script_path, &.{}, tmp.path(), null);
    defer _ = cores.close();

    const ended = try cores.startCore(&.{}, null);
    if (ended.stdin.swap(io, null)) |stdin| stdin.close(io);
    const deadline_ms = Io.Clock.awake.now(io).toMilliseconds() + 5_000;
    while (ended.isRunning() and Io.Clock.awake.now(io).toMilliseconds() < deadline_ms) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(!ended.isRunning());
    _ = try cores.startCore(&.{}, null);
    try testing.expect(cores.findSpawned("s1") != null);

    var ctx: u8 = 0;
    try cores.unloadSession(arena, "s1", &ctx, noopDisconnect);
    try testing.expectEqual(null, cores.findSpawned("s1"));
}

test "Cores: concurrent unloadSession and resolveTarget on spawned core do not race" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "s1");
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "s1", "sock" });
    var server = try (try runtime.unixAddress(sock_path)).listen(io, .{});
    var server_owned = true;
    defer if (server_owned) server.deinit(io);

    const DrainServer = struct {
        fn run(io_inner: Io, srv_init: Io.net.Server) void {
            var srv = srv_init;
            defer srv.deinit(io_inner);
            while (true) {
                const stream = srv.accept(io_inner) catch return;
                stream.close(io_inner);
            }
        }
    };
    var draining = try io.concurrent(DrainServer.run, .{ io, server });
    server_owned = false;
    defer draining.cancel(io);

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

    const first_core = try cores.startCore(&.{}, null);
    cores.setFirst(.{ .spawned = first_core });

    var reader_started: Io.Event = .unset;
    var done: std.atomic.Value(bool) = .init(false);
    const Reader = struct {
        fn run(io_inner: Io, target_cores: *Cores, started: *Io.Event, stop_flag: *const std.atomic.Value(bool)) void {
            var reader_arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
            defer reader_arena.deinit();
            started.set(io_inner);
            while (!stop_flag.load(.acquire)) {
                for ([_][]const u8{ "", "s1" }) |sid| {
                    if (target_cores.resolveTarget(reader_arena.allocator(), sid) catch null) |target| {
                        _ = target.socketPath(io_inner) catch continue;
                    }
                }
                _ = reader_arena.reset(.retain_capacity);
                io_inner.sleep(.fromMilliseconds(1), .awake) catch return;
            }
        }
    };
    var reader = try io.concurrent(Reader.run, .{ io, &cores, &reader_started, &done });
    var reader_joined = false;
    defer if (!reader_joined) {
        done.store(true, .release);
        reader.await(io);
    };

    reader_started.waitUncancelable(io);
    var ctx: u8 = 0;
    try cores.unloadSession(arena, "s1", &ctx, noopDisconnect);
    done.store(true, .release);
    reader.await(io);
    reader_joined = true;

    try testing.expect((try cores.resolveTarget(arena, "")) == null);
}

//! Merges saved session journals with live cores discovered from runtime
//! directories and queries each live core's current status.

const std = @import("std");

const protocol = @import("protocol.zig");
const session_dirs = @import("session_dirs.zig");
const shims = @import("shims.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Live state reported by a running core.
pub const LiveState = enum {
    idle,
    running,
    blocked,

    pub fn fromStatus(status: protocol.Status) LiveState {
        if (status.blocked != null) return .blocked;
        if (status.run != null) return .running;
        return .idle;
    }

    pub fn label(self: LiveState) []const u8 {
        return switch (self) {
            .idle => "idle",
            .running => "running",
            .blocked => "waiting on a dialog",
        };
    }
};

/// One session entry shown in a UI session picker.
pub const Entry = struct {
    id: []const u8,
    cwd: []const u8,
    mtime_ms: i64,
    title: []const u8 = "",
    preview: []const u8,
    /// True if an exclusive lock is held on the session's journal file.
    locked: bool,
    /// Unix socket path of a live core serving this session, if any.
    socket: ?[]const u8 = null,
    /// Current status of the live core, if one is running for this session.
    live: ?LiveState = null,

    /// True when the journal is locked on disk by a process without a live runtime socket.
    pub fn olderCore(self: Entry) bool {
        return self.locked and self.live == null;
    }

    pub fn deinit(self: Entry, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.cwd);
        gpa.free(self.title);
        gpa.free(self.preview);
        if (self.socket) |path| gpa.free(path);
    }
};

pub fn freeEntries(gpa: Allocator, entries: []const Entry) void {
    for (entries) |entry| entry.deinit(gpa);
    gpa.free(entries);
}

/// Metadata already known in-process for a live session (for example, the core
/// a UI is currently attached to), avoiding a redundant socket probe.
pub const Known = struct {
    id: []const u8,
    cwd: []const u8,
    title: []const u8 = "",
    preview: []const u8 = "",
    state: LiveState,
    socket: ?[]const u8 = null,
};

/// Lists saved sessions under `sessions_root` merged with live cores under
/// `runtime_parent`. When `cwd_filter` is non-null, includes only sessions
/// belonging to that directory (resolving symlinks when possible).
pub fn list(
    gpa: Allocator,
    io: Io,
    sessions_root: ?[]const u8,
    runtime_parent: ?[]const u8,
    cwd_filter: ?[]const u8,
    known: []const Known,
) ![]Entry {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const canonical_filter: ?[]const u8 = if (cwd_filter) |dir| canonicalPath(arena, io, dir) else null;

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| entry.deinit(gpa);
        entries.deinit(gpa);
    }

    if (sessions_root) |root| {
        const saved = try session_dirs.list(gpa, io, root, cwd_filter);
        defer session_dirs.freeSummaries(gpa, saved);
        try entries.ensureTotalCapacity(gpa, saved.len);
        for (saved) |summary| {
            const id = try gpa.dupe(u8, summary.id);
            errdefer gpa.free(id);
            const cwd = try gpa.dupe(u8, summary.cwd);
            errdefer gpa.free(cwd);
            const title = try gpa.dupe(u8, summary.title);
            errdefer gpa.free(title);
            const preview = try gpa.dupe(u8, summary.preview);
            errdefer gpa.free(preview);
            entries.appendAssumeCapacity(.{
                .id = id,
                .cwd = cwd,
                .mtime_ms = summary.mtime_ms,
                .title = title,
                .preview = preview,
                .locked = summary.locked,
            });
        }
    }

    const now_ms = Io.Clock.real.now(io).toMilliseconds();

    for (known) |item| {
        if (item.id.len == 0) continue;
        try mergeLive(gpa, arena, io, &entries, canonical_filter, now_ms, .{
            .id = item.id,
            .cwd = item.cwd,
            .title = item.title,
            .preview = item.preview,
            .state = item.state,
            .socket = item.socket,
        });
    }

    if (runtime_parent) |parent| {
        const cores = try shims.liveCores(arena, io, parent);
        for (cores) |core| {
            if (hasKnown(known, core.id)) {
                // Record the socket path if the known entry did not already carry one.
                if (findIndex(entries.items, core.id)) |idx| {
                    if (entries.items[idx].socket == null) {
                        entries.items[idx].socket = try gpa.dupe(u8, core.socket);
                    }
                }
                continue;
            }
            const info = probeSocket(gpa, io, core.socket) orelse continue;
            defer info.deinit(gpa);
            const id = if (info.id.len > 0) info.id else core.id;
            try mergeLive(gpa, arena, io, &entries, canonical_filter, now_ms, .{
                .id = id,
                .cwd = info.cwd,
                .title = info.title,
                .preview = info.preview,
                .state = .fromStatus(info.status),
                .socket = core.socket,
            });
        }
    }

    std.mem.sort(Entry, entries.items, {}, entryOrder);
    return entries.toOwnedSlice(gpa);
}

fn hasKnown(known: []const Known, id: []const u8) bool {
    for (known) |item| if (std.mem.eql(u8, item.id, id)) return true;
    return false;
}

fn findIndex(entries: []const Entry, id: []const u8) ?usize {
    for (entries, 0..) |entry, idx| if (std.mem.eql(u8, entry.id, id)) return idx;
    return null;
}

fn mergeLive(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    entries: *std.ArrayList(Entry),
    canonical_filter: ?[]const u8,
    now_ms: i64,
    item: Known,
) !void {
    if (findIndex(entries.items, item.id)) |idx| {
        const entry = &entries.items[idx];
        entry.live = item.state;
        if (item.socket) |sock| {
            const copy = try gpa.dupe(u8, sock);
            if (entry.socket) |old| gpa.free(old);
            entry.socket = copy;
        }
        if (entry.cwd.len == 0 and item.cwd.len > 0) {
            const copy = try gpa.dupe(u8, item.cwd);
            gpa.free(entry.cwd);
            entry.cwd = copy;
        }
        if (item.title.len > 0) {
            const copy = try gpa.dupe(u8, item.title);
            gpa.free(entry.title);
            entry.title = copy;
        }
        if (entry.preview.len == 0 and item.preview.len > 0) {
            const copy = try gpa.dupe(u8, item.preview);
            gpa.free(entry.preview);
            entry.preview = copy;
        }
        return;
    }
    if (canonical_filter) |wanted| {
        if (item.cwd.len == 0) return;
        const actual = canonicalPath(arena, io, item.cwd);
        if (!std.mem.eql(u8, actual, wanted)) return;
    }
    const id = try gpa.dupe(u8, item.id);
    errdefer gpa.free(id);
    const cwd = try gpa.dupe(u8, item.cwd);
    errdefer gpa.free(cwd);
    const title = try gpa.dupe(u8, item.title);
    errdefer gpa.free(title);
    const preview = try gpa.dupe(u8, item.preview);
    errdefer gpa.free(preview);
    const socket: ?[]const u8 = if (item.socket) |sock| try gpa.dupe(u8, sock) else null;
    errdefer if (socket) |sock| gpa.free(sock);
    try entries.append(gpa, .{
        .id = id,
        .cwd = cwd,
        .mtime_ms = now_ms,
        .title = title,
        .preview = preview,
        .locked = false,
        .socket = socket,
        .live = item.state,
    });
}

fn canonicalPath(arena: Allocator, io: Io, path: []const u8) []const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = Io.Dir.cwd().realPathFile(io, path, &buffer) catch return path;
    return arena.dupe(u8, buffer[0..len]) catch path;
}

fn entryOrder(_: void, a: Entry, b: Entry) bool {
    const a_live = a.live != null;
    const b_live = b.live != null;
    if (a_live != b_live) return a_live;
    if (a.mtime_ms != b.mtime_ms) return a.mtime_ms > b.mtime_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

const probe_timeout_ms: c_int = 250;

/// Connects to `socket_path`, sends a single `status` request, and returns the
/// parsed `SessionInfo`. Returns null if the core is unreachable or slow.
pub fn probeSocket(gpa: Allocator, io: Io, socket_path: []const u8) ?protocol.SessionInfo {
    const address = shims.unixAddress(socket_path) catch return null;
    const stream = address.connect(io) catch return null;
    const file: Io.File = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } };
    defer file.close(io);

    if (!setSocketTimeout(file.handle, probe_timeout_ms)) return null;

    var write_buf: [128]u8 = undefined;
    var writer = file.writerStreaming(io, &write_buf);
    wire.writeRequest(&writer.interface, .{ .id = 0, .method = .status }) catch return null;
    writer.interface.flush() catch return null;

    var read_buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(64 * 1024)) catch return null;
    _ = reader.interface.takeByte() catch return null;

    const methods: wire.Methods = .{ .of = probeMethod };
    const message = wire.readMessage(gpa, line.written(), methods) catch return null;
    switch (message) {
        .response => |resp| switch (resp.outcome) {
            .result => |res| switch (res) {
                .status => |info| return info,
                else => {
                    message.deinit(gpa);
                    return null;
                },
            },
            .err => {
                message.deinit(gpa);
                return null;
            },
        },
        else => {
            message.deinit(gpa);
            return null;
        },
    }
}

fn probeMethod(_: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    return if (id == 0) .status else null;
}

fn setSocketTimeout(fd: std.posix.fd_t, ms: c_int) bool {
    const tv: std.posix.timeval = .{
        .sec = @divTrunc(ms, 1000),
        .usec = @rem(ms, 1000) * 1000,
    };
    const rcv = std.c.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        @ptrCast(&tv),
        @sizeOf(std.posix.timeval),
    );
    const snd = std.c.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        @ptrCast(&tv),
        @sizeOf(std.posix.timeval),
    );
    return rcv == 0 and snd == 0;
}

const testing = std.testing;
const helpers = @import("testing.zig");
const Journal = @import("Journal.zig");
const Core = @import("agent/core.zig").Core;
const Registry = @import("registry.zig").Registry;
const remote = @import("remote.zig");

test "list merges saved sessions, live unrecorded cores, and older-core locks" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var temp = try helpers.TempDir.init();
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "sessions");
    try temp.dir.createDirPath(io, "work");
    try temp.dir.createDirPath(io, "other");
    try temp.dir.createDirPath(io, "runtime");

    const sessions_root = try Io.Dir.path.join(arena, &.{ temp.path(), "sessions" });
    const work = try Io.Dir.path.join(arena, &.{ temp.path(), "work" });
    const other = try Io.Dir.path.join(arena, &.{ temp.path(), "other" });
    const runtime_parent = try Io.Dir.path.join(arena, &.{ temp.path(), "runtime" });

    // Create two saved sessions in `work`: one unlocked, one locked by an older core (no socket).
    const work_dir = try session_dirs.openDir(io, sessions_root, work);
    defer work_dir.close(io);

    const idle_id = "20260101T000001-00000001";
    var j1: Journal = undefined;
    try j1.create(io, work_dir, idle_id, work);
    _ = try j1.user("saved prompt", 1000);
    j1.close();

    const old_id = "20260101T000002-00000002";
    var j2: Journal = undefined;
    try j2.create(io, work_dir, old_id, work);
    _ = try j2.user("older core prompt", 2000);
    defer j2.close();

    // Start a real live unrecorded core on a runtime socket under `runtime_parent`.
    const live_id = "20260101T000003-00000003";
    const live_dir = try Io.Dir.path.join(arena, &.{ runtime_parent, live_id });
    try Io.Dir.cwd().createDirPath(io, live_dir);
    try shims.writePid(io, live_dir, std.c.getpid());
    const sock_path = try Io.Dir.path.join(arena, &.{ live_dir, shims.socket_name });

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
    var sock = try shims.Socket.listen(testing.allocator, io, live_dir, null, socket_ui.ui());
    defer sock.destroy();

    // Include one known live session in `other` to verify cwd filtering.
    const known = [_]Known{.{
        .id = "20260101T000004-00000004",
        .cwd = other,
        .preview = "other project",
        .state = .running,
    }};

    const cwd_entries = try list(testing.allocator, io, sessions_root, runtime_parent, work, &known);
    defer freeEntries(testing.allocator, cwd_entries);
    try testing.expectEqual(@as(usize, 3), cwd_entries.len);
    // Live session sorted first.
    try testing.expectEqualStrings(live_id, cwd_entries[0].id);
    try testing.expectEqual(LiveState.idle, cwd_entries[0].live.?);
    try testing.expectEqualStrings(sock_path, cwd_entries[0].socket.?);
    try testing.expect(!cwd_entries[0].olderCore());
    // Older-core locked session detected cleanly.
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

    // `all` (null cwd_filter) includes the `other` known live session too.
    const all_entries = try list(testing.allocator, io, sessions_root, runtime_parent, null, &known);
    defer freeEntries(testing.allocator, all_entries);
    try testing.expectEqual(@as(usize, 4), all_entries.len);
}

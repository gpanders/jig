//! Merges saved session journals with live cores discovered from runtime
//! directories and queries each live core's current status.

const std = @import("std");

const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const session_dirs = @import("dirs.zig");
const runtime = @import("../runtime/runtime.zig");
const wire = @import("../protocol/wire.zig");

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
        owned.deinit(gpa, self);
    }
};

pub fn freeEntries(gpa: Allocator, entries: []const Entry) void {
    owned.deinit(gpa, entries);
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
        var moved: usize = 0;
        defer {
            for (saved[moved..]) |summary| summary.deinit(gpa);
            gpa.free(saved);
        }
        try entries.ensureTotalCapacity(gpa, saved.len);
        for (saved) |summary| {
            entries.appendAssumeCapacity(.{
                .id = summary.id,
                .cwd = summary.cwd,
                .mtime_ms = summary.mtime_ms,
                .title = summary.title,
                .preview = summary.preview,
                .locked = summary.locked,
            });
            moved += 1;
        }
    }

    const now_ms = Io.Clock.real.now(io).toMilliseconds();

    for (known) |item| {
        if (item.id.len == 0) continue;
        try mergeLive(gpa, arena, io, &entries, canonical_filter, now_ms, item);
    }

    if (runtime_parent) |parent| {
        const cores = try runtime.liveCores(arena, io, parent);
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
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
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
    const address = runtime.unixAddress(socket_path) catch return null;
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

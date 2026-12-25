//! Merges saved session journals with live cores discovered from runtime
//! directories and queries each live core's current status.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const helpers = @import("../testing.zig");
const session_dirs = @import("dirs.zig");
const Journal = @import("Journal.zig");

pub const createdMs = Journal.createdMs;

/// Live state reported by a running core.
pub const LiveState = enum {
    idle,
    running,
    blocked,

    pub fn fromInfo(info: protocol.SessionInfo) LiveState {
        return switch (info.state) {
            .idle, .failed => .idle,
            .running => .running,
            .waiting => .blocked,
        };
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
    /// Session variables encoded as a JSON object, or empty when none.
    vars: []const u8 = "",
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
    vars: []const u8 = "",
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
                .vars = summary.vars,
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
                if (findIndex(entries.items, core.id)) |idx| {
                    if (entries.items[idx].socket == null) {
                        entries.items[idx].socket = try gpa.dupe(u8, core.socket);
                    }
                }
                continue;
            }
            const status = probeStatus(gpa, io, core.socket, .{ .vars = true }) orelse continue;
            defer status.deinit(gpa);
            const info = status.session;
            const id = if (info.id.len > 0) info.id else core.id;
            try mergeLive(gpa, arena, io, &entries, canonical_filter, now_ms, .{
                .id = id,
                .cwd = info.cwd,
                .title = info.title,
                .preview = info.preview,
                .vars = if (status.vars) |v| v.text else "",
                .state = .fromInfo(info),
                .socket = core.socket,
            });
        }
    }

    std.sort.heap(Entry, entries.items, {}, entryOrder);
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
        if (item.vars.len > 0) {
            const copy = try gpa.dupe(u8, item.vars);
            if (entry.vars.len > 0) gpa.free(entry.vars);
            entry.vars = copy;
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
    const vars = try gpa.dupe(u8, item.vars);
    errdefer gpa.free(vars);
    const socket: ?[]const u8 = if (item.socket) |sock| try gpa.dupe(u8, sock) else null;
    errdefer if (socket) |sock| gpa.free(sock);
    try entries.append(gpa, .{
        .id = id,
        .cwd = cwd,
        .mtime_ms = createdMs(item.id) orelse now_ms,
        .title = title,
        .preview = preview,
        .vars = vars,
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

const probe_timeout_ms = 250;

/// Connects to `socket_path`, sends a single `status` request with `req`, and
/// returns the parsed `Status`. Returns null if the core is unreachable or slow.
pub fn probeStatus(gpa: Allocator, io: Io, socket_path: []const u8, req: protocol.StatusRequest) ?protocol.Status {
    const address = runtime.unixAddress(socket_path) catch return null;
    const stream = address.connect(io) catch return null;
    defer stream.close(io);
    var timer = io.concurrent(hangUpLate, .{ io, stream }) catch return null;
    defer timer.cancel(io);
    return askStatus(gpa, io, stream, req);
}

/// Connects to `socket_path`, sends a single `status` request, and returns the
/// parsed `SessionInfo`. Returns null if the core is unreachable or slow.
pub fn probeSocket(gpa: Allocator, io: Io, socket_path: []const u8) ?protocol.SessionInfo {
    var result = probeStatus(gpa, io, socket_path, .{}) orelse return null;
    const info = result.session;
    result.session = .{};
    result.deinit(gpa);
    return info;
}

/// Shuts `stream` down after the probe timeout, which ends a read that waits on it.
fn hangUpLate(io: Io, stream: Io.net.Stream) void {
    io.sleep(.fromMilliseconds(probe_timeout_ms), .awake) catch return;
    // ziglint-ignore: Z026
    stream.shutdown(io, .both) catch {};
}

fn askStatus(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    req: protocol.StatusRequest,
) ?protocol.Status {
    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    wire.writeRequest(&writer.interface, .{ .id = 0, .method = .{ .status = req } }) catch return null;
    writer.interface.flush() catch return null;

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(64 * 1024)) catch return null;
    _ = reader.interface.takeByte() catch return null;

    const methods: wire.Methods = .{ .of = probeMethod };
    const message = wire.readMessage(gpa, line.written(), methods) catch return null;
    switch (message) {
        .response => |resp| switch (resp.outcome) {
            .result => |res| switch (res) {
                .status => |result| return result,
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

const testing = std.testing;

/// Answers one `status` request on `server` with a session id, or holds the
/// connection without an answer until canceled.
fn serveStatus(io: Io, server: *Io.net.Server, answers: bool) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    _ = try reader.interface.takeDelimiterInclusive('\n');
    if (!answers) {
        try io.sleep(.fromSeconds(60), .awake);
        return;
    }
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    const outcome: protocol.Response.Outcome = .{ .result = .{ .status = .{ .session = .{ .id = "s1" } } } };
    try wire.writeMessage(&writer.interface, .{ .response = .{ .id = 0, .outcome = outcome } });
    try writer.interface.flush();
}

fn checkProbe(io: Io, dir: []const u8) !void {
    var buffer: [Io.net.UnixAddress.max_len]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/sock", .{dir});
    var server = try (try runtime.unixAddress(path)).listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveStatus, .{ io, &server, true });
    defer serving.cancel(io) catch {};

    const info = probeSocket(testing.allocator, io, path) orelse return error.TestUnexpectedResult;
    defer info.deinit(testing.allocator);
    try testing.expectEqualStrings("s1", info.id);
}

test "a probe returns the status of a core that answers" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkProbe);
}

test "a probe of a core that does not answer gives up after its timeout" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    try Io.Dir.cwd().createDirPath(io, "run");
    var server = try (try runtime.unixAddress("run/sock")).listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveStatus, .{ io, &server, false });
    defer serving.cancel(io) catch {};

    const start = Io.Clock.awake.now(io);
    try testing.expectEqual(null, probeSocket(testing.allocator, io, "run/sock"));
    const waited = start.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(waited >= probe_timeout_ms);
    try testing.expect(waited < 2 * probe_timeout_ms);
}

test "an unsaved session is listed by its creation time" {
    const known: [2]Known = .{
        .{ .id = "20260102T030405-0123abcd", .cwd = "/a", .state = .idle },
        .{ .id = "20260102T030406-0123abcd", .cwd = "/a", .state = .idle },
    };
    const entries = try list(testing.allocator, testing.io, null, null, null, &known);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(2, entries.len);
    try testing.expectEqual(1_767_323_046_000, entries[0].mtime_ms);
    try testing.expectEqual(1_767_323_045_000, entries[1].mtime_ms);
}

//! Client for live jig cores over their Unix sockets.
//! Resolves session targets, executes typed or raw JSON-RPC requests,
//! reconstructs transcript turns from replay, tracks wait conditions from
//! live protocol events, and starts detached `jig serve` cores.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const helpers = @import("../testing.zig");
const child_process = @import("child.zig");

pub const default_rpc_timeout_ms: u64 = 10_000;
pub const default_start_timeout_ms: u64 = 15_000;
const start_poll_ms: u64 = 25;

pub const ParsedTarget = struct {
    kind: Kind,
    agent_num: ?u32 = null,

    pub const Kind = union(enum) {
        socket: []const u8,
        session: []const u8,
    };
};

pub const ResolvedTarget = struct {
    socket: []const u8,
    id: []const u8,
    agent_num: ?u32 = null,
};

pub const ResolveError = Allocator.Error || error{
    EmptyTarget,
    NotFound,
    Ambiguous,
    InsecureRuntimeDir,
};

/// Parses a session target into a socket path (`unix://...`) or session query
/// with an optional `/N` agent number suffix.
pub fn parseTarget(raw: []const u8) error{EmptyTarget}!ParsedTarget {
    if (raw.len == 0) return error.EmptyTarget;
    if (std.mem.startsWith(u8, raw, "unix://")) {
        const path = raw["unix://".len..];
        if (path.len == 0) return error.EmptyTarget;
        return .{ .kind = .{ .socket = path } };
    }
    if (std.mem.findScalarLast(u8, raw, '/')) |slash| {
        const suffix = raw[slash + 1 ..];
        if (slash > 0 and suffix.len > 0) {
            if (std.fmt.parseInt(u32, suffix, 10)) |num| {
                return .{
                    .kind = .{ .session = raw[0..slash] },
                    .agent_num = num,
                };
            } else |_| {}
        }
    }
    return .{ .kind = .{ .session = raw } };
}

/// Resolves a target against live core sockets in `runtime_parent`.
/// On `error.Ambiguous`, appends all matching session IDs to `matches` when non-null.
pub fn resolveLive(
    arena: Allocator,
    io: Io,
    runtime_parent: []const u8,
    raw: []const u8,
    matches: ?*std.ArrayList([]const u8),
) ResolveError!ResolvedTarget {
    const parsed = parseTarget(raw) catch return error.EmptyTarget;
    switch (parsed.kind) {
        .socket => |path| return .{
            .socket = try arena.dupe(u8, path),
            .id = "",
            .agent_num = parsed.agent_num,
        },
        .session => |query| {
            const cores = try listLiveCoresVerified(arena, io, runtime_parent);
            var candidates: std.ArrayList(runtime.LiveCore) = .empty;
            for (cores) |core| {
                if (std.mem.eql(u8, core.id, query)) {
                    return .{
                        .socket = core.socket,
                        .id = core.id,
                        .agent_num = parsed.agent_num,
                    };
                }
                if (std.mem.find(u8, core.id, query) != null) {
                    try candidates.append(arena, core);
                }
            }
            if (candidates.items.len == 0) return error.NotFound;
            if (candidates.items.len > 1) {
                if (matches) |out| {
                    for (candidates.items) |cand| try out.append(arena, cand.id);
                }
                return error.Ambiguous;
            }
            return .{
                .socket = candidates.items[0].socket,
                .id = candidates.items[0].id,
                .agent_num = parsed.agent_num,
            };
        },
    }
}

/// Lists live core sockets under `runtime_parent` after verifying the parent
/// directory is private to the current user. Ignores `ui-*` directories.
pub fn listLiveCoresVerified(
    arena: Allocator,
    io: Io,
    runtime_parent: []const u8,
) (Allocator.Error || error{InsecureRuntimeDir})![]runtime.LiveCore {
    runtime.verifyPrivateDir(io, runtime_parent) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return error.InsecureRuntimeDir,
    };
    return runtime.liveCores(arena, io, runtime_parent);
}

/// Parsed value of a CLI `--agent` flag: a number (`N` or `/N`) or a full agent ID.
pub const AgentSpec = union(enum) {
    number: u32,
    id: []const u8,
};

/// Parses a CLI `--agent` flag value into an agent number (`N` or `/N`) or a
/// full agent ID. Rejects empty strings and malformed `/...` values.
pub fn parseAgentSpec(raw: []const u8) error{InvalidAgent}!AgentSpec {
    if (raw.len == 0) return error.InvalidAgent;
    if (raw[0] == '/') {
        const num = std.fmt.parseInt(u32, raw[1..], 10) catch return error.InvalidAgent;
        return .{ .number = num };
    }
    if (std.fmt.parseInt(u32, raw, 10)) |num| return .{ .number = num } else |_| {}
    return .{ .id = protocol.bareId(raw) };
}

/// Formats an agent ID from a session ID and optional agent number.
/// Root agent (`null` or `0`) uses the bare session ID.
pub fn agentIdFor(arena: Allocator, session_id: []const u8, agent_num: ?u32) Allocator.Error![]const u8 {
    const num = agent_num orelse return arena.dupe(u8, session_id);
    if (num == 0) return arena.dupe(u8, session_id);
    return arena.print("{s}/{d}", .{ session_id, num });
}

/// Resolves the canonical agent ID for a CLI command, preferring an explicit
/// `--agent` spec over an inline `/N` suffix on `TARGET`.
pub fn resolveAgentId(
    arena: Allocator,
    session_id: []const u8,
    flag_spec: ?AgentSpec,
    target_num: ?u32,
) Allocator.Error![]const u8 {
    if (flag_spec) |spec| return switch (spec) {
        .number => |num| agentIdFor(arena, session_id, num),
        .id => |id| arena.dupe(u8, id),
    };
    return agentIdFor(arena, session_id, target_num);
}

pub const CallError = Allocator.Error || error{
    Timeout,
    Disconnected,
    WriteFailed,
    ReadFailed,
    ProtocolError,
    RpcError,
};

pub const RpcFailure = struct {
    code: protocol.Response.Error.Code,
    message: []const u8,

    pub fn deinit(self: RpcFailure, gpa: Allocator) void {
        gpa.free(self.message);
    }
};

/// Synchronous and streaming client connection to one live jig core.
pub const Conn = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    read_buf: []u8,
    write_buf: []u8,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    next_id: protocol.RequestId = 1,
    active_id: protocol.RequestId = 0,
    active_method: ?std.meta.Tag(protocol.Request.Method) = null,
    last_error: ?RpcFailure = null,

    const io_buf_size: usize = 64 * 1024;

    pub fn connect(gpa: Allocator, io: Io, socket_path: []const u8) !*Conn {
        const address = try runtime.unixAddress(socket_path);
        const stream = try address.connect(io);
        errdefer stream.close(io);

        const self = try gpa.create(Conn);
        errdefer gpa.destroy(self);

        const read_buf = try gpa.alloc(u8, io_buf_size);
        errdefer gpa.free(read_buf);
        const write_buf = try gpa.alloc(u8, io_buf_size);
        errdefer gpa.free(write_buf);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .read_buf = read_buf,
            .write_buf = write_buf,
            .reader = stream.reader(io, read_buf),
            .writer = stream.writer(io, write_buf),
        };
        return self;
    }

    pub fn close(self: *Conn) void {
        self.clearError();
        self.stream.close(self.io);
        self.gpa.free(self.read_buf);
        self.gpa.free(self.write_buf);
        self.gpa.destroy(self);
    }

    pub fn clearError(self: *Conn) void {
        if (self.last_error) |err| {
            err.deinit(self.gpa);
            self.last_error = null;
        }
    }

    /// Sends one typed request and returns its assigned request ID.
    pub fn sendRequest(self: *Conn, method: protocol.Request.Method) CallError!protocol.RequestId {
        const id = self.next_id;
        self.next_id += 1;
        wire.writeRequest(&self.writer.interface, .{ .id = id, .method = method }) catch return error.WriteFailed;
        self.writer.interface.flush() catch return error.WriteFailed;
        return id;
    }

    /// Reads one raw JSON line without its line break. Returns false when there
    /// are no more complete lines.
    pub fn readLine(self: *Conn, out: *Io.Writer.Allocating, timeout_ms: ?u64) CallError!bool {
        out.clearRetainingCapacity();
        var timed_out: std.atomic.Value(bool) = .init(false);
        var timer: ?Io.Future(void) = if (timeout_ms) |ms|
            self.io.concurrent(runtime.hangUpAfter, .{ self.io, self.stream, ms, &timed_out }) catch null
        else
            null;
        defer if (timer) |*t| t.cancel(self.io);

        return self.readLineUnchecked(out, &timed_out);
    }

    /// Reads one raw JSON line while an outer deadline guard owns `timed_out`.
    pub fn readLineWithFlag(
        self: *Conn,
        out: *Io.Writer.Allocating,
        timed_out: *const std.atomic.Value(bool),
    ) CallError!bool {
        out.clearRetainingCapacity();
        return self.readLineUnchecked(out, timed_out);
    }

    fn readLineUnchecked(
        self: *Conn,
        out: *Io.Writer.Allocating,
        timed_out: *const std.atomic.Value(bool),
    ) CallError!bool {
        const text = wire.readLine(&self.reader.interface, out, wire.max_line_bytes) catch |err| return switch (err) {
            error.LineTooLong => error.ProtocolError,
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => if (timed_out.load(.acquire)) error.Timeout else error.Disconnected,
        };
        if (text == null and timed_out.load(.acquire)) return error.Timeout;
        return text != null;
    }

    /// Reads and parses one protocol delivery. Returns null on clean EOF.
    pub fn readDelivery(
        self: *Conn,
        gpa: Allocator,
        line: *Io.Writer.Allocating,
        timed_out: *const std.atomic.Value(bool),
    ) CallError!?protocol.Delivery {
        const got = try self.readLineWithFlag(line, timed_out);
        if (!got) return null;
        const methods: wire.Methods = .{ .ctx = self, .of = lookupMethod };
        return wire.readDelivery(gpa, line.written(), methods) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return error.ProtocolError,
        };
    }

    /// Sends `method` and blocks until its matching response arrives, discarding
    /// interleaved notifications.
    pub fn call(
        self: *Conn,
        gpa: Allocator,
        method: protocol.Request.Method,
        timeout_ms: ?u64,
    ) CallError!protocol.Response.Result {
        return self.callTracking(gpa, method, null, timeout_ms);
    }

    /// Applies `delivery` to `tracker`. Requests a replay of the last turn
    /// when the core dropped messages.
    fn track(self: *Conn, tracker: *Tracker, delivery: protocol.Delivery) CallError!void {
        try tracker.apply(delivery);
        if (delivery.message != .messages_dropped) return;
        _ = try self.sendRequest(.{ .replay = .{ .agent = tracker.target, .limit = 1, .stream = false } });
    }

    /// Sends `method` and blocks until its matching response arrives, feeding
    /// interleaved notifications into `tracker` when non-null.
    pub fn callTracking(
        self: *Conn,
        gpa: Allocator,
        method: protocol.Request.Method,
        tracker: ?*Tracker,
        timeout_ms: ?u64,
    ) CallError!protocol.Response.Result {
        self.clearError();
        const id = try self.sendRequest(method);
        self.active_id = id;
        self.active_method = std.meta.activeTag(method);
        defer self.active_method = null;

        var timed_out: std.atomic.Value(bool) = .init(false);
        var timer: ?Io.Future(void) = if (timeout_ms) |ms|
            self.io.concurrent(runtime.hangUpAfter, .{ self.io, self.stream, ms, &timed_out }) catch null
        else
            null;
        defer if (timer) |*t| t.cancel(self.io);

        var line: Io.Writer.Allocating = .init(gpa);
        defer line.deinit();

        while (true) {
            const delivery = (try self.readDelivery(gpa, &line, &timed_out)) orelse return error.Disconnected;
            switch (delivery.message) {
                .response => |resp| {
                    if (resp.id != id) {
                        delivery.deinit(gpa);
                        continue;
                    }
                    if (delivery.agent) |agent| gpa.free(agent);
                    switch (resp.outcome) {
                        .result => |res| {
                            return res;
                        },
                        .err => |rpc_err| {
                            self.last_error = .{
                                .code = rpc_err.code,
                                .message = rpc_err.message,
                            };
                            return error.RpcError;
                        },
                    }
                },
                else => {
                    defer delivery.deinit(gpa);
                    if (tracker) |t| try self.track(t, delivery);
                },
            }
        }
    }

    /// Attaches to the core as a named client and returns the initial snapshot.
    pub fn attach(self: *Conn, gpa: Allocator, name: []const u8, timeout_ms: ?u64) CallError!protocol.Attached {
        const res = try self.call(gpa, .{ .attach = .{ .version = protocol.version, .name = name } }, timeout_ms);
        return switch (res) {
            .attach => |attached| attached,
            else => {
                owned.deinit(gpa, res);
                return error.ProtocolError;
            },
        };
    }

    /// Queries `status` with selective field flags and returns the full response.
    pub fn statusFull(
        self: *Conn,
        gpa: Allocator,
        req: protocol.StatusRequest,
        timeout_ms: ?u64,
    ) CallError!protocol.Status {
        const res = try self.call(gpa, .{ .status = req }, timeout_ms);
        return switch (res) {
            .status => |result| result,
            else => {
                owned.deinit(gpa, res);
                return error.ProtocolError;
            },
        };
    }

    /// Queries `status` with default flags and returns the session's state.
    pub fn status(self: *Conn, gpa: Allocator, timeout_ms: ?u64) CallError!protocol.SessionInfo {
        var rest = try self.statusFull(gpa, .{}, timeout_ms);
        const info = rest.session;
        rest.session = .{};
        rest.deinit(gpa);
        return info;
    }

    /// Sends a raw JSON-RPC request and returns the raw matching response line.
    pub fn callRaw(
        self: *Conn,
        arena: Allocator,
        method_name: []const u8,
        params_json: ?[]const u8,
        timeout_ms: ?u64,
    ) CallError![]u8 {
        const id = self.next_id;
        self.next_id += 1;

        var json: std.json.Stringify = .{ .writer = &self.writer.interface };
        json.beginObject() catch return error.WriteFailed;
        json.objectField("id") catch return error.WriteFailed;
        json.write(id) catch return error.WriteFailed;
        json.objectField("method") catch return error.WriteFailed;
        json.write(method_name) catch return error.WriteFailed;
        if (params_json) |raw_params| {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_params, .{}) catch
                return error.ProtocolError;
            json.objectField("params") catch return error.WriteFailed;
            json.write(parsed) catch return error.WriteFailed;
        }
        json.endObject() catch return error.WriteFailed;
        self.writer.interface.writeByte('\n') catch return error.WriteFailed;
        self.writer.interface.flush() catch return error.WriteFailed;

        var timed_out: std.atomic.Value(bool) = .init(false);
        var timer: ?Io.Future(void) = if (timeout_ms) |ms|
            self.io.concurrent(runtime.hangUpAfter, .{ self.io, self.stream, ms, &timed_out }) catch null
        else
            null;
        defer if (timer) |*t| t.cancel(self.io);

        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();

        while (true) {
            const got = try self.readLineWithFlag(&line, &timed_out);
            if (!got) return error.Disconnected;
            const raw = line.written();
            if (matchesResponseId(arena, raw, id)) {
                return arena.dupe(u8, raw);
            }
        }
    }

    /// Only a replay can be outstanding beside the active request.
    fn lookupMethod(ctx: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
        const self: *const Conn = @ptrCast(@alignCast(ctx.?));
        if (self.active_method) |m| {
            if (id == self.active_id) return m;
        }
        return if (id < self.next_id) .replay else null;
    }
};

fn matchesResponseId(arena: Allocator, raw: []const u8, id: protocol.RequestId) bool {
    const Envelope = struct { id: ?protocol.RequestId = null };
    const env = std.json.parseFromSliceLeaky(Envelope, arena, raw, .{ .ignore_unknown_fields = true }) catch
        return false;
    return env.id == id;
}

/// Probes one live socket for its `SessionInfo` within `timeout_ms`.
pub fn probeStatus(gpa: Allocator, io: Io, socket_path: []const u8, timeout_ms: u64) !protocol.SessionInfo {
    const conn = try Conn.connect(gpa, io, socket_path);
    defer conn.close();
    return conn.status(gpa, timeout_ms);
}

pub const ToolEntry = struct {
    id: []const u8,
    name: []const u8,
    summary: []const u8,
    result_summary: []const u8 = "",
    /// The text of the result, without part titles.
    output: []const u8 = "",
    is_error: bool = false,
};

pub const Turn = struct {
    role: Role,
    text: []const u8,
    /// The post's name, when `role` is `post`.
    name: []const u8 = "",
    /// The post's sender kind, when `role` is `post`.
    origin: ?protocol.PostOrigin = null,
    /// The id of the agent that sent the post, or empty.
    from: []const u8 = "",
    time: i64 = 0,
    tools: []const ToolEntry = &.{},

    pub const Role = enum { user, assistant, post };
};

/// Reconstructs conversation turns from a stream of replay messages.
pub const ReplayCollector = struct {
    arena: Allocator,
    include_tools: bool = false,
    turns: std.ArrayList(Turn) = .empty,
    cur_text: std.ArrayList(u8) = .empty,
    cur_tools: std.ArrayList(ToolEntry) = .empty,
    cur_time: i64 = 0,
    in_reply: bool = false,

    pub fn apply(self: *ReplayCollector, message: protocol.Message) Allocator.Error!void {
        switch (message) {
            .user_message => |prompt| {
                try self.flushReply();
                try self.turns.append(self.arena, .{
                    .role = .user,
                    .text = try self.arena.dupe(u8, prompt.text orelse ""),
                    .time = prompt.time orelse 0,
                });
            },
            .post => |post| {
                try self.flushReply();
                try self.turns.append(self.arena, .{
                    .role = .post,
                    .text = try self.arena.dupe(u8, post.text orelse ""),
                    .name = try self.arena.dupe(u8, post.name),
                    .origin = post.origin,
                    .from = try self.arena.dupe(u8, post.from_agent),
                    .time = post.time orelse 0,
                });
            },
            .reply => |reply| {
                try self.flushReply();
                self.in_reply = true;
                self.cur_time = reply.time;
                try self.cur_text.appendSlice(self.arena, reply.text);
            },
            .tool_call => |call| {
                if (self.in_reply and self.include_tools) {
                    try self.cur_tools.append(self.arena, .{
                        .id = try self.arena.dupe(u8, call.call_id),
                        .name = try self.arena.dupe(u8, call.name),
                        .summary = try blockText(self.arena, call.summary),
                    });
                }
            },
            .tool_result => |res| {
                if (self.in_reply and self.include_tools) {
                    for (self.cur_tools.items) |*tool| {
                        if (std.mem.eql(u8, tool.id, res.call_id)) {
                            tool.result_summary = try blockText(self.arena, res.summary);
                            tool.output = try bodyText(self.arena, res.body);
                            tool.is_error = res.is_error;
                            break;
                        }
                    }
                }
            },
            else => {},
        }
    }

    pub fn finish(self: *ReplayCollector) Allocator.Error![]Turn {
        try self.flushReply();
        return self.turns.items;
    }

    fn flushReply(self: *ReplayCollector) Allocator.Error!void {
        if (!self.in_reply) return;
        self.in_reply = false;
        if (self.cur_text.items.len == 0 and self.cur_tools.items.len == 0) {
            self.cur_text.clearRetainingCapacity();
            self.cur_tools.clearRetainingCapacity();
            return;
        }
        const text = try self.arena.dupe(u8, self.cur_text.items);
        const tools_copy = try self.arena.dupe(ToolEntry, self.cur_tools.items);
        self.cur_text.clearRetainingCapacity();
        self.cur_tools.clearRetainingCapacity();
        try self.turns.append(self.arena, .{
            .role = .assistant,
            .text = text,
            .time = self.cur_time,
            .tools = tools_copy,
        });
    }
};

fn blockText(arena: Allocator, block: protocol.Block) Allocator.Error![]const u8 {
    return arena.dupe(u8, block.text);
}

fn bodyText(arena: Allocator, body: protocol.Body) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (body) |part| {
        const text = part.bundle.plainText();
        if (text.len == 0) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
        try out.appendSlice(arena, text);
    }
    return out.items;
}

/// Subscribes to `agent_id`, replays its history back until there are at least
/// `min_turns` turns, or all of it when 0, and returns the turns in `arena`.
pub fn replayTurns(
    gpa: Allocator,
    arena: Allocator,
    conn: *Conn,
    agent_id: []const u8,
    min_turns: u32,
    include_tools: bool,
    timeout_ms: ?u64,
) CallError![]Turn {
    const sub = try conn.call(gpa, .{ .subscribe = .{ .agent = agent_id, .stream = false } }, timeout_ms);
    owned.deinit(gpa, sub);

    var turns: []Turn = &.{};
    var to: ?u32 = null;
    while (true) {
        const page = try replayPage(gpa, arena, conn, agent_id, to, include_tools, timeout_ms);
        turns = try std.mem.concat(arena, Turn, &.{ page.turns, turns });
        const from = page.from orelse break;
        if (from == 0 or (min_turns > 0 and turns.len >= min_turns)) break;
        to = from - 1;
    }
    return turns;
}

const replay_page_entries: u32 = 200;

const Page = struct { turns: []Turn, from: ?u32 };

/// Replays the page that ends with the entry `to`, or the last page.
fn replayPage(
    gpa: Allocator,
    arena: Allocator,
    conn: *Conn,
    agent_id: []const u8,
    to: ?u32,
    include_tools: bool,
    timeout_ms: ?u64,
) CallError!Page {
    conn.clearError();
    const replay: protocol.Request.Method = .{ .replay = .{
        .agent = agent_id,
        .to = to,
        .limit = replay_page_entries,
        .stream = false,
    } };
    var req_id = try conn.sendRequest(replay);
    conn.active_id = req_id;
    conn.active_method = .replay;
    defer conn.active_method = null;

    var timed_out: std.atomic.Value(bool) = .init(false);
    var timer: ?Io.Future(void) = if (timeout_ms) |ms|
        conn.io.concurrent(runtime.hangUpAfter, .{ conn.io, conn.stream, ms, &timed_out }) catch null
    else
        null;
    defer if (timer) |*t| t.cancel(conn.io);

    var collector: ReplayCollector = .{ .arena = arena, .include_tools = include_tools };
    var in_replay = false;
    var got_response = false;
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();

    while (true) {
        const delivery = (try conn.readDelivery(gpa, &line, &timed_out)) orelse return error.Disconnected;
        defer delivery.deinit(gpa);
        switch (delivery.message) {
            .response => |resp| {
                if (resp.id != req_id) continue;
                switch (resp.outcome) {
                    .result => got_response = true,
                    .err => |rpc_err| {
                        conn.last_error = .{
                            .code = rpc_err.code,
                            .message = try gpa.dupe(u8, rpc_err.message),
                        };
                        return error.RpcError;
                    },
                }
            },
            .messages_dropped => {
                collector = .{ .arena = arena, .include_tools = include_tools };
                in_replay = false;
                got_response = false;
                req_id = try conn.sendRequest(replay);
                conn.active_id = req_id;
            },
            .replay_started => in_replay = got_response,
            .replay_ended => |page| {
                if (in_replay) return .{ .turns = try collector.finish(), .from = page.from };
            },
            else => {
                if (in_replay) try collector.apply(delivery.message);
            },
        }
    }
}

pub const WaitCondition = enum {
    quiescent,
    idle,
    dialog,
    failed,
    any,
};

pub const WaitReason = enum {
    quiescent,
    idle,
    dialog,
    failed,
};

pub const WaitOutcome = struct {
    reason: WaitReason,
    target: []const u8,
    last_error: ?[]const u8 = null,
    reply_text: []const u8 = "",
    running_agents: usize = 0,
    running_jobs: usize = 0,
    open_dialogs: usize = 0,
};

const TrackedAgent = struct {
    id: []const u8,
    parent: []const u8,
    running: bool,
    failed: bool,
    ended_time: ?i64 = null,
    last_error: ?[]const u8 = null,
};

/// In-memory state tracker for wait conditions across an agent subtree.
pub const Tracker = struct {
    arena: Allocator,
    target: []const u8,
    agents: std.ArrayList(TrackedAgent) = .empty,
    /// Each running job's agent, keyed by job ID.
    running_jobs: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Each open dialog's owning agent (empty when unowned), keyed by dialog ID.
    open_dialogs: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    reply_buf: std.ArrayList(u8) = .empty,
    saw_target_transition: bool = false,
    /// Set by `messages_dropped` until the target's replay ends, since the
    /// replay can hold the reply that the core dropped.
    replay_pending: bool = false,

    pub fn init(arena: Allocator, status: protocol.Status, target: []const u8) Allocator.Error!Tracker {
        var self: Tracker = .{
            .arena = arena,
            .target = try arena.dupe(u8, protocol.bareId(target)),
        };
        for (status.agents orelse &.{}) |snap| {
            try self.upsertSnapshot(snap, false);
        }
        for (status.jobs orelse &.{}) |job| {
            if (job.status == null) {
                try self.putJob(job);
            }
        }
        for (status.dialogs orelse &.{}) |dialog| {
            try self.putDialog(dialog);
        }
        return self;
    }

    fn putJob(self: *Tracker, job: protocol.Job) Allocator.Error!void {
        const agent = try self.arena.dupe(u8, protocol.bareId(job.agent));
        try self.running_jobs.put(self.arena, try self.arena.dupe(u8, job.id), agent);
    }

    fn putDialog(self: *Tracker, dialog: protocol.Dialog) Allocator.Error!void {
        const agent = try self.arena.dupe(u8, protocol.bareId(dialog.agent));
        try self.open_dialogs.put(self.arena, dialog.id, agent);
    }

    fn upsertSnapshot(self: *Tracker, snap: protocol.AgentSnapshot, track_transition: bool) Allocator.Error!void {
        const bare = protocol.bareId(snap.agent.id);
        const running = snap.state.started_ms != null;
        const failed = if (snap.state.ended) |e| e.reason == .failed or e.@"error" != null else false;
        const ended_time: ?i64 = if (snap.state.ended) |e| e.time else null;
        const err_copy: ?[]const u8 = if (snap.state.ended) |e|
            if (e.@"error") |msg| try self.arena.dupe(u8, msg) else null
        else
            null;
        if (self.findAgent(bare)) |agent| {
            const changed = agent.running != running or agent.failed != failed or agent.ended_time != ended_time;
            agent.running = running;
            agent.failed = failed;
            agent.ended_time = ended_time;
            agent.last_error = err_copy;
            if (track_transition and changed and std.mem.eql(u8, bare, self.target)) {
                self.saw_target_transition = true;
            }
        } else {
            try self.agents.append(self.arena, .{
                .id = try self.arena.dupe(u8, bare),
                .parent = try self.arena.dupe(u8, protocol.bareId(snap.agent.parent)),
                .running = running,
                .failed = failed,
                .ended_time = ended_time,
                .last_error = err_copy,
            });
            if (track_transition and std.mem.eql(u8, bare, self.target)) {
                self.saw_target_transition = true;
            }
        }
    }

    fn isTarget(self: *const Tracker, delivery_agent: []const u8) bool {
        return delivery_agent.len == 0 or std.mem.eql(u8, delivery_agent, self.target);
    }

    pub fn apply(self: *Tracker, delivery: protocol.Delivery) Allocator.Error!void {
        const delivery_agent = if (delivery.agent) |a| protocol.bareId(a) else "";
        switch (delivery.message) {
            .agent_started => |snap| try self.upsertSnapshot(snap, true),
            .agent_updated => |snap| try self.upsertSnapshot(snap, true),
            .job_started => |job| {
                if (job.status == null) {
                    try self.putJob(job);
                } else {
                    _ = self.running_jobs.remove(job.id);
                }
            },
            .job_ended => |ev| {
                _ = self.running_jobs.remove(ev.id);
            },
            .job_removed => |id| {
                _ = self.running_jobs.remove(id);
            },
            .dialog_opened => |dialog| {
                try self.putDialog(dialog);
            },
            .dialog_closed => |id| {
                _ = self.open_dialogs.remove(id);
            },
            .reply => |reply| {
                if (self.isTarget(delivery_agent)) {
                    self.reply_buf.clearRetainingCapacity();
                    try self.reply_buf.appendSlice(self.arena, reply.text);
                }
            },
            .user_message, .tool_result => {
                const queued = delivery.message == .user_message and delivery.message.user_message.queued;
                if (!queued and self.isTarget(delivery_agent)) {
                    self.reply_buf.clearRetainingCapacity();
                }
            },
            .messages_dropped => {
                self.replay_pending = true;
                self.running_jobs.clearRetainingCapacity();
                self.reply_buf.clearRetainingCapacity();
            },
            .replay_ended => {
                if (self.isTarget(delivery_agent)) self.replay_pending = false;
            },
            else => {},
        }
    }

    pub fn check(self: *const Tracker, condition: WaitCondition, require_transition: bool) ?WaitOutcome {
        if (self.replay_pending) return null;
        const running_subtree = self.runningInSubtree();
        const jobs = self.jobsInSubtree();
        const dialogs = self.dialogsInSubtree();
        const target_agent = self.findAgentConst(self.target);
        const target_running = if (target_agent) |a| a.running else false;
        const target_failed = if (target_agent) |a| a.failed else false;
        const target_error = if (target_agent) |a| a.last_error else null;

        const reason: ?WaitReason = switch (condition) {
            .dialog => if (dialogs > 0) .dialog else null,
            .failed => if (target_failed and (!require_transition or self.saw_target_transition)) .failed else null,
            .idle => if (!target_running and (!require_transition or self.saw_target_transition)) .idle else null,
            .quiescent => if (running_subtree == 0 and jobs == 0 and
                (!require_transition or self.saw_target_transition)) .quiescent else null,
            .any => blk: {
                if (dialogs > 0) break :blk .dialog;
                if (target_failed and (!require_transition or self.saw_target_transition)) break :blk .failed;
                if (running_subtree == 0 and jobs == 0 and (!require_transition or self.saw_target_transition)) {
                    break :blk .quiescent;
                }
                break :blk null;
            },
        };
        const matched = reason orelse return null;
        return .{
            .reason = matched,
            .target = self.target,
            .last_error = target_error,
            .reply_text = self.reply_buf.items,
            .running_agents = running_subtree,
            .running_jobs = jobs,
            .open_dialogs = dialogs,
        };
    }

    fn findAgent(self: *Tracker, id: []const u8) ?*TrackedAgent {
        for (self.agents.items) |*agent| {
            if (std.mem.eql(u8, agent.id, id)) return agent;
        }
        return null;
    }

    fn findAgentConst(self: *const Tracker, id: []const u8) ?*const TrackedAgent {
        for (self.agents.items) |*agent| {
            if (std.mem.eql(u8, agent.id, id)) return agent;
        }
        return null;
    }

    fn runningInSubtree(self: *const Tracker) usize {
        var count: usize = 0;
        for (self.agents.items) |agent| {
            if (agent.running and self.inSubtree(agent.id)) count += 1;
        }
        return count;
    }

    fn jobsInSubtree(self: *const Tracker) usize {
        var count: usize = 0;
        var owners = self.running_jobs.valueIterator();
        while (owners.next()) |owner| count += @intFromBool(self.inSubtree(owner.*));
        return count;
    }

    fn dialogsInSubtree(self: *const Tracker) usize {
        var count: usize = 0;
        var owners = self.open_dialogs.valueIterator();
        while (owners.next()) |owner| {
            if (owner.*.len > 0 and self.inSubtree(owner.*)) count += 1;
        }
        return count;
    }

    fn inSubtree(self: *const Tracker, id: []const u8) bool {
        var cur = id;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            if (std.mem.eql(u8, cur, self.target)) return true;
            const agent = self.findAgentConst(cur) orelse return false;
            if (agent.parent.len == 0) return false;
            cur = agent.parent;
        }
        return false;
    }
};

/// Waits on `conn` until `tracker` matches `condition` or `timeout_ms` expires.
pub fn waitUntil(
    gpa: Allocator,
    conn: *Conn,
    tracker: *Tracker,
    condition: WaitCondition,
    require_transition: bool,
    timeout_ms: ?u64,
) CallError!WaitOutcome {
    if (tracker.check(condition, require_transition)) |outcome| return outcome;

    var timed_out: std.atomic.Value(bool) = .init(false);
    var timer: ?Io.Future(void) = if (timeout_ms) |ms|
        conn.io.concurrent(runtime.hangUpAfter, .{ conn.io, conn.stream, ms, &timed_out }) catch null
    else
        null;
    defer if (timer) |*t| t.cancel(conn.io);

    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();

    while (true) {
        const delivery = (try conn.readDelivery(gpa, &line, &timed_out)) orelse return error.Disconnected;
        defer delivery.deinit(gpa);
        try conn.track(tracker, delivery);
        if (tracker.check(condition, require_transition)) |outcome| return outcome;
    }
}

pub const StartOptions = struct {
    cwd: []const u8,
    exe: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    title: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    no_init: bool = false,
    /// An absolute path.
    lua: ?[]const u8 = null,
    no_session: bool = false,
    /// An absolute path.
    log_dir: ?[]const u8 = null,
    timeout_ms: u64 = default_start_timeout_ms,
};

pub const Started = struct {
    info: protocol.SessionInfo,
    socket: []const u8,
    pid: u32,
};

/// Spawns a detached `jig serve` process in `opts.cwd`, waits until its Unix
/// socket accepts connections, optionally sets its title, and returns its info.
/// On `error.CoreExited`, `reason` is the core's error output.
pub fn startDetached(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: StartOptions,
    reason: *[]const u8,
) !Started {
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, opts.cwd, arena);
    var dir = try Io.Dir.cwd().openDir(io, cwd, .{});
    dir.close(io);
    const exe = if (opts.exe) |path|
        try Io.Dir.cwd().realPathFileAlloc(io, path, arena)
    else
        try std.process.executablePathAlloc(io, arena);

    const parent = try runtime.runtimeParent(arena, io, env);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ exe, "serve" });
    if (opts.session_id) |sid| try argv.appendSlice(arena, &.{ "--session", sid });
    if (opts.model) |model| try argv.appendSlice(arena, &.{ "--model", model });
    if (opts.thinking) |level| try argv.appendSlice(arena, &.{ "--thinking", @tagName(level) });
    if (opts.no_init) try argv.append(arena, "--no-init");
    if (opts.lua) |path| try argv.appendSlice(arena, &.{ "--lua", path });
    if (opts.no_session) try argv.append(arena, "--no-session");
    if (opts.log_dir) |path| try argv.appendSlice(arena, &.{ "--log-dir", path });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    const child_pid: u32 = if (child.id) |pid| @intCast(pid) else 0;

    const sock = sock: {
        // lint-ignore: J011 -- the child was spawned with a stderr pipe
        var watch: Watch = .{ .io = io, .stderr = child.stderr.? };
        child.stderr = null;
        defer watch.stderr.close(io);
        var reading = io.concurrent(Watch.read, .{&watch}) catch |err| {
            child_process.killNow(&child, io);
            return err;
        };
        defer reading.cancel(io);
        var waiting = io.concurrent(Watch.wait, .{ &watch, &child }) catch |err| {
            child_process.killNow(&child, io);
            return err;
        };
        defer waiting.cancel(io);
        break :sock waitForStartedSocket(
            arena,
            io,
            parent,
            opts.session_id,
            child_pid,
            opts.timeout_ms,
            &watch.exited,
        ) catch |err| {
            if (err == error.CoreExited) {
                // ziglint-ignore: Z026 -- a late reader leaves a shorter reason
                watch.drained.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch {};
                reading.cancel(io);
                reason.* = try arena.dupe(u8, watch.output.summary(8));
            }
            return err;
        };
    };

    const conn = try Conn.connect(gpa, io, sock);
    defer conn.close();
    if (opts.title) |title| {
        const session = try conn.status(gpa, default_rpc_timeout_ms);
        defer session.deinit(gpa);
        const set_res = try conn.call(
            gpa,
            .{ .agent_update = .{ .agent = session.id, .title = title } },
            default_rpc_timeout_ms,
        );
        owned.deinit(gpa, set_res);
    }
    const info = try conn.status(gpa, default_rpc_timeout_ms);
    return .{
        .info = info,
        .socket = sock,
        .pid = child_pid,
    };
}

/// Observes a starting core's error output and exit.
const Watch = struct {
    io: Io,
    stderr: Io.File,
    output: child_process.Tail = .{},
    drained: Io.Event = .unset,
    exited: Io.Event = .unset,

    fn read(self: *Watch) void {
        defer self.drained.set(self.io);
        // ziglint-ignore: Z026 -- the output read before the error is kept
        self.output.fill(self.io, self.stderr) catch {};
    }

    fn wait(self: *Watch, child: *std.process.Child) void {
        _ = child.wait(self.io) catch return;
        self.exited.set(self.io);
    }
};

fn waitForStartedSocket(
    arena: Allocator,
    io: Io,
    parent: []const u8,
    session_id: ?[]const u8,
    child_pid: u32,
    timeout_ms: u64,
    exited: *const Io.Event,
) ![]const u8 {
    const began = Io.Clock.awake.now(io);
    const limit_ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;

    while (true) {
        if (session_id) |sid| {
            if (try runtime.liveSocket(arena, io, parent, sid)) |sock| return sock;
        } else {
            const cores = try runtime.liveCores(arena, io, parent);
            for (cores) |core| {
                const dir = Io.Dir.path.dirname(core.socket) orelse continue;
                if (child_pid != 0) {
                    if (runtime.readPid(io, dir)) |pid| {
                        if (pid == child_pid) return core.socket;
                    }
                }
            }
        }
        if (exited.isSet()) return error.CoreExited;
        if (began.untilNow(io, .awake).nanoseconds >= limit_ns) return error.Timeout;
        try io.sleep(.fromMilliseconds(start_poll_ms), .awake);
    }
}

const testing = std.testing;

test "parseTarget parses exact session, agent suffix, unix socket, and rejects empty" {
    try testing.expectError(error.EmptyTarget, parseTarget(""));
    try testing.expectError(error.EmptyTarget, parseTarget("unix://"));

    const sock = try parseTarget("unix:///tmp/a/sock");
    try testing.expectEqualStrings("/tmp/a/sock", sock.kind.socket);
    try testing.expectEqual(@as(?u32, null), sock.agent_num);

    const exact = try parseTarget("20261209T171354-8af6ff5e");
    try testing.expectEqualStrings("20261209T171354-8af6ff5e", exact.kind.session);
    try testing.expectEqual(@as(?u32, null), exact.agent_num);

    const child = try parseTarget("8af6ff5e/3");
    try testing.expectEqualStrings("8af6ff5e", child.kind.session);
    try testing.expectEqual(@as(?u32, 3), child.agent_num);

    const non_numeric = try parseTarget("foo/bar");
    try testing.expectEqualStrings("foo/bar", non_numeric.kind.session);
    try testing.expectEqual(@as(?u32, null), non_numeric.agent_num);
}

test "agentIdFor maps root to bare session id and children to slash form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("sess-1", try agentIdFor(arena, "sess-1", null));
    try testing.expectEqualStrings("sess-1", try agentIdFor(arena, "sess-1", 0));
    try testing.expectEqualStrings("sess-1/2", try agentIdFor(arena, "sess-1", 2));
}

test "parseAgentSpec and resolveAgentId accept N, /N, and full agent ids" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(AgentSpec{ .number = 0 }, try parseAgentSpec("0"));
    try testing.expectEqual(AgentSpec{ .number = 2 }, try parseAgentSpec("2"));
    try testing.expectEqual(AgentSpec{ .number = 0 }, try parseAgentSpec("/0"));
    try testing.expectEqual(AgentSpec{ .number = 3 }, try parseAgentSpec("/3"));
    try testing.expectEqualStrings("sess-1", (try parseAgentSpec("sess-1")).id);
    try testing.expectEqualStrings("sess-1", (try parseAgentSpec("sess-1/0")).id);
    try testing.expectEqualStrings("sess-1/4", (try parseAgentSpec("sess-1/4")).id);

    try testing.expectError(error.InvalidAgent, parseAgentSpec(""));
    try testing.expectError(error.InvalidAgent, parseAgentSpec("/"));
    try testing.expectError(error.InvalidAgent, parseAgentSpec("/abc"));
    try testing.expectError(error.InvalidAgent, parseAgentSpec("/-1"));

    try testing.expectEqualStrings("sess-1", try resolveAgentId(arena, "sess-1", try parseAgentSpec("0"), 2));
    try testing.expectEqualStrings("sess-1", try resolveAgentId(arena, "sess-1", try parseAgentSpec("/0"), 2));
    try testing.expectEqualStrings("sess-1/3", try resolveAgentId(arena, "sess-1", try parseAgentSpec("/3"), null));
    try testing.expectEqualStrings("sess-1/4", try resolveAgentId(arena, "sess-1", try parseAgentSpec("sess-1/4"), 1));
    try testing.expectEqualStrings("sess-1/2", try resolveAgentId(arena, "sess-1", null, 2));
}

test "resolveLive matches exact id, unique substring, and reports ambiguous matches" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const parent = try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" });
    try runtime.ensurePrivateParent(io, parent);

    const dir_a = try Io.Dir.path.join(arena, &.{ parent, "20261209-aaaa1111" });
    const dir_b = try Io.Dir.path.join(arena, &.{ parent, "20261209-bbbb2222" });
    try Io.Dir.cwd().createDir(io, dir_a, .fromMode(0o700));
    try Io.Dir.cwd().createDir(io, dir_b, .fromMode(0o700));

    const sock_a = try Io.Dir.path.join(arena, &.{ dir_a, runtime.socket_name });
    const sock_b = try Io.Dir.path.join(arena, &.{ dir_b, runtime.socket_name });
    var srv_a = try (try runtime.unixAddress(sock_a)).listen(io, .{});
    defer srv_a.deinit(io);
    var srv_b = try (try runtime.unixAddress(sock_b)).listen(io, .{});
    defer srv_b.deinit(io);

    const exact = try resolveLive(arena, io, parent, "20261209-aaaa1111", null);
    try testing.expectEqualStrings("20261209-aaaa1111", exact.id);
    try testing.expectEqualStrings(sock_a, exact.socket);

    const sub = try resolveLive(arena, io, parent, "bbbb/4", null);
    try testing.expectEqualStrings("20261209-bbbb2222", sub.id);
    try testing.expectEqual(@as(?u32, 4), sub.agent_num);

    var amb: std.ArrayList([]const u8) = .empty;
    try testing.expectError(error.Ambiguous, resolveLive(arena, io, parent, "20261209", &amb));
    try testing.expectEqual(@as(usize, 2), amb.items.len);

    try testing.expectError(error.NotFound, resolveLive(arena, io, parent, "zzzz", null));

    const direct = try resolveLive(arena, io, parent, try arena.print("unix://{s}", .{sock_a}), null);
    try testing.expectEqualStrings(sock_a, direct.socket);
}

test "ReplayCollector reconstructs turns from replies and optionally collects tools" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var col: ReplayCollector = .{ .arena = arena, .include_tools = true };
    try col.apply(.{ .user_message = .{ .text = "hi", .time = 10 } });
    try col.apply(.{ .reply = .{ .time = 20, .thinking = "hm", .text = "hello world" } });
    try col.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "bash",
        .summary = .{ .text = "echo ok" },
    } });
    try col.apply(.{ .tool_result = .{
        .call_id = "c1",
        .is_error = false,
        .summary = .{ .text = "ok" },
        .body = &.{
            .{ .title = try protocol.ui_content.titleOf(arena, "out"), .bundle = try .initPlain(arena, "first\n") },
            .{ .bundle = try .initPlain(arena, "second") },
        },
        .time = 25,
    } });
    try col.apply(.{ .post = .{ .name = "watcher.done", .text = "done", .origin = .client, .time = 26 } });

    const turns = try col.finish();
    try testing.expectEqual(@as(usize, 3), turns.len);
    try testing.expectEqual(Turn.Role.user, turns[0].role);
    try testing.expectEqualStrings("hi", turns[0].text);
    try testing.expectEqual(Turn.Role.assistant, turns[1].role);
    try testing.expectEqualStrings("hello world", turns[1].text);
    try testing.expectEqual(@as(usize, 1), turns[1].tools.len);
    try testing.expectEqualStrings("bash", turns[1].tools[0].name);
    try testing.expectEqualStrings("ok", turns[1].tools[0].result_summary);
    try testing.expectEqualStrings("first\nsecond", turns[1].tools[0].output);
    try testing.expectEqual(Turn.Role.post, turns[2].role);
    try testing.expectEqualStrings("watcher.done", turns[2].name);
    try testing.expectEqual(protocol.PostOrigin.client, turns[2].origin.?);

    var no_tools: ReplayCollector = .{ .arena = arena, .include_tools = false };
    try no_tools.apply(.{ .user_message = .{ .text = "run it", .time = 1 } });
    try no_tools.apply(.{ .reply = .{ .time = 2, .thinking = "", .text = "" } });
    try no_tools.apply(.{ .tool_call = .{
        .call_id = "c2",
        .name = "bash",
        .summary = .{ .text = "ls" },
    } });
    try no_tools.apply(.{ .reply = .{ .time = 3, .thinking = "", .text = "done" } });
    const filtered = try no_tools.finish();
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqual(Turn.Role.user, filtered[0].role);
    try testing.expectEqual(Turn.Role.assistant, filtered[1].role);
    try testing.expectEqualStrings("done", filtered[1].text);
}

test "Tracker tracks subtree quiescence, running jobs, dialogs, failures, and reply text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root_agent: protocol.Agent = .{
        .id = "s1",
        .parent = "",
        .call_id = "",
        .name = "root",
        .title = "",
        .cwd = "/tmp",
    };
    const child_agent: protocol.Agent = .{
        .id = "s1/1",
        .parent = "s1",
        .call_id = "c1",
        .name = "child",
        .title = "",
        .cwd = "/tmp",
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &.{
            .{ .agent = root_agent, .state = .{ .started_ms = 100 } },
            .{ .agent = child_agent, .state = .{ .started_ms = 101 } },
        },
        .jobs = &.{
            .{ .id = "s1/1", .agent = "s1", .tool = "bash", .started_ms = 102 },
        },
    };

    var tracker: Tracker = try .init(arena, status, "s1");
    try testing.expect(tracker.check(.quiescent, false) == null);
    try testing.expect(tracker.check(.idle, false) == null);

    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{
        .time = 101,
        .thinking = "",
        .text = "checking",
    } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .tool_result = .{
        .call_id = "c9",
        .is_error = false,
        .summary = .{ .text = "ok" },
        .time = 102,
    } } });
    try testing.expectEqualStrings("", tracker.reply_buf.items);

    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{
        .time = 105,
        .thinking = "",
        .text = "final answer",
    } } });
    try tracker.apply(.{ .message = .{ .agent_updated = .{
        .agent = root_agent,
        .state = .{ .ended = .{ .reason = .completed, .time = 110 } },
    } } });

    const idle_out = tracker.check(.idle, true).?;
    try testing.expectEqual(WaitReason.idle, idle_out.reason);
    try testing.expectEqualStrings("final answer", idle_out.reply_text);
    try testing.expect(tracker.check(.quiescent, false) == null);

    try tracker.apply(.{ .message = .{ .agent_updated = .{
        .agent = child_agent,
        .state = .{ .ended = .{ .reason = .completed, .time = 115 } },
    } } });
    try testing.expect(tracker.check(.quiescent, false) == null);

    try tracker.apply(.{ .message = .{ .job_ended = .{ .id = "s1/1", .status = .completed, .ended_ms = 120 } } });
    const q_out = tracker.check(.quiescent, false).?;
    try testing.expectEqual(WaitReason.quiescent, q_out.reason);
    try testing.expectEqual(@as(usize, 0), q_out.running_jobs);

    try tracker.apply(.{ .message = .{ .dialog_opened = .{
        .id = 7,
        .agent = "s1",
        .activity = "Approve?",
        .questions = &.{},
    } } });
    try testing.expectEqual(WaitReason.dialog, tracker.check(.any, false).?.reason);
    try testing.expectEqual(WaitReason.quiescent, tracker.check(.quiescent, false).?.reason);

    try tracker.apply(.{ .message = .{ .dialog_closed = 7 } });
    try tracker.apply(.{ .message = .{ .agent_updated = .{
        .agent = root_agent,
        .state = .{ .ended = .{ .reason = .failed, .time = 130, .@"error" = "boom" } },
    } } });
    const fail_out = tracker.check(.failed, false).?;
    try testing.expectEqual(WaitReason.failed, fail_out.reason);
    try testing.expectEqualStrings("boom", fail_out.last_error.?);
}

test "a job holds up only a wait on its agent or an agent above it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ids = [_][3][]const u8{ .{ "s1", "", "root" }, .{ "s1/1", "s1", "one" }, .{ "s1/2", "s1", "two" } };
    var agents: [ids.len]protocol.AgentSnapshot = undefined;
    for (ids, &agents) |id, *agent| agent.* = .{
        .agent = .{ .id = id[0], .parent = id[1], .call_id = "", .name = id[2], .title = "", .cwd = "/tmp" },
        .state = .{},
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &agents,
        .jobs = &.{.{ .id = "s1/2/1", .agent = "s1/2", .tool = "bash", .started_ms = 1 }},
    };

    for ([_][]const u8{ "s1", "s1/1", "s1/2" }, [_]usize{ 1, 0, 1 }) |target, jobs| {
        var tracker: Tracker = try .init(arena, status, target);
        const outcome = tracker.check(.quiescent, false);
        try testing.expectEqual(jobs == 0, outcome != null);
        try testing.expectEqual(jobs == 0, tracker.check(.any, false) != null);
        try testing.expectEqual(jobs, tracker.check(.idle, false).?.running_jobs);
    }
}

test "Tracker counts only open dialogs owned by the target agent or an agent below it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const agents = [_]protocol.AgentSnapshot{
        .{ .agent = .{ .id = "s1", .parent = "", .call_id = "", .name = "root", .title = "", .cwd = "/tmp" } },
        .{ .agent = .{ .id = "s1/1", .parent = "s1", .call_id = "c1", .name = "a", .title = "", .cwd = "/tmp" } },
        .{ .agent = .{ .id = "s1/1/1", .parent = "s1/1", .call_id = "c2", .name = "b", .title = "", .cwd = "/tmp" } },
        .{ .agent = .{ .id = "s1/2", .parent = "s1", .call_id = "c3", .name = "c", .title = "", .cwd = "/tmp" } },
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &agents,
        .dialogs = &.{
            .{ .id = 1, .agent = "", .questions = &.{} },
            .{ .id = 2, .agent = "s1/2", .questions = &.{} },
        },
    };

    for ([_][]const u8{ "s1", "s1/1", "s1/2" }, [_]usize{ 1, 0, 1 }) |target, expected| {
        var tracker: Tracker = try .init(arena, status, target);
        try testing.expectEqual(expected > 0, tracker.check(.dialog, false) != null);
        try testing.expectEqual(expected, tracker.check(.idle, false).?.open_dialogs);
    }

    var child: Tracker = try .init(arena, status, "s1/1");
    try testing.expect(child.check(.dialog, false) == null);
    try child.apply(.{ .message = .{ .dialog_opened = .{ .id = 3, .agent = "s1/1/1", .questions = &.{} } } });
    try testing.expectEqual(WaitReason.dialog, child.check(.dialog, false).?.reason);
    try testing.expectEqual(@as(usize, 1), child.check(.any, false).?.open_dialogs);
    try child.apply(.{ .message = .{ .dialog_closed = 3 } });
    try testing.expect(child.check(.dialog, false) == null);

    const unowned_only: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &agents,
        .dialogs = &.{.{ .id = 4, .agent = "", .questions = &.{} }},
    };
    var root: Tracker = try .init(arena, unowned_only, "s1");
    try testing.expect(root.check(.dialog, false) == null);
    try testing.expectEqual(WaitReason.quiescent, root.check(.any, false).?.reason);
    try testing.expectEqual(@as(usize, 0), root.check(.idle, false).?.open_dialogs);
}

test "after messages_dropped, Tracker matches only once the target's replay ends, with the replayed reply" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root_agent: protocol.Agent = .{
        .id = "s1",
        .parent = "",
        .call_id = "",
        .name = "root",
        .title = "",
        .cwd = "/tmp",
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &.{.{ .agent = root_agent, .state = .{ .started_ms = 100 } }},
    };
    var tracker: Tracker = try .init(arena, status, "s1");
    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{ .time = 101, .thinking = "", .text = "early" } } });

    try tracker.apply(.{ .message = .messages_dropped });
    try tracker.apply(.{ .message = .{ .agent_updated = .{
        .agent = root_agent,
        .state = .{ .ended = .{ .reason = .completed, .time = 110 } },
    } } });
    try testing.expect(tracker.check(.idle, true) == null);
    try testing.expect(tracker.check(.any, true) == null);

    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_started = .{} } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{ .time = 101, .thinking = "", .text = "early" } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{ .time = 105, .thinking = "", .text = "final" } } });
    try testing.expect(tracker.check(.idle, true) == null);
    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_ended = .{} } });

    const outcome = tracker.check(.idle, true).?;
    try testing.expectEqual(WaitReason.idle, outcome.reason);
    try testing.expectEqualStrings("final", outcome.reply_text);
}

test "messages_dropped keeps running jobs ahead of replay_ended so quiescent waits stay blocked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root_agent: protocol.Agent = .{
        .id = "s1",
        .parent = "",
        .call_id = "",
        .name = "root",
        .title = "",
        .cwd = "/tmp",
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &.{.{ .agent = root_agent, .state = .{} }},
        .jobs = &.{.{ .id = "s1/1", .agent = "s1", .tool = "bash", .started_ms = 100 }},
    };
    var tracker: Tracker = try .init(arena, status, "s1");

    try tracker.apply(.{ .message = .messages_dropped });
    try tracker.apply(.{ .message = .{ .job_started = .{
        .id = "s1/1",
        .agent = "s1",
        .tool = "bash",
        .started_ms = 100,
    } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_started = .{} } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_ended = .{} } });
    try testing.expect(tracker.check(.quiescent, false) == null);
    try testing.expect(tracker.check(.any, false) == null);

    try tracker.apply(.{ .message = .{ .job_ended = .{ .id = "s1/1", .status = .completed, .ended_ms = 110 } } });
    try testing.expectEqual(WaitReason.quiescent, tracker.check(.quiescent, false).?.reason);
}

test "Tracker clears reply on user_message and counts new ended time across messages_dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root_agent: protocol.Agent = .{
        .id = "s1",
        .parent = "",
        .call_id = "",
        .name = "root",
        .title = "",
        .cwd = "/tmp",
    };
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &.{.{ .agent = root_agent, .state = .{ .ended = .{ .reason = .completed, .time = 100 } } }},
    };
    var tracker: Tracker = try .init(arena, status, "s1");

    try tracker.apply(.{ .message = .{ .job_started = .{
        .id = "s1/1",
        .agent = "s1",
        .call_id = "c1",
        .tool = "bash",
        .summary = "old",
        .started_ms = 10,
    } } });
    try testing.expectEqual(@as(usize, 1), tracker.running_jobs.count());
    try tracker.apply(.{ .message = .messages_dropped });
    try testing.expectEqual(@as(usize, 0), tracker.running_jobs.count());
    try tracker.apply(.{ .message = .{ .agent_updated = .{
        .agent = root_agent,
        .state = .{ .ended = .{ .reason = .completed, .time = 200 } },
    } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_started = .{} } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .reply = .{ .time = 90, .thinking = "", .text = "prior" } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .user_message = .{ .text = "next", .time = 150 } } });
    try tracker.apply(.{ .agent = "s1", .message = .{ .replay_ended = .{} } });

    const outcome = tracker.check(.idle, true).?;
    try testing.expectEqual(WaitReason.idle, outcome.reason);
    try testing.expectEqualStrings("", outcome.reply_text);
}

test "callTracking requests a replay after each messages_dropped and settles once it ends" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sub.sock" });
    var server = try (try runtime.unixAddress(sock_path)).listen(io, .{});
    defer server.deinit(io);

    const Server = struct {
        fn run(s_io: Io, srv: *Io.net.Server) !void {
            const stream = try srv.accept(s_io);
            defer stream.close(s_io);
            var in_buf: [256]u8 = undefined;
            var reader = stream.reader(s_io, &in_buf);
            var line: Io.Writer.Allocating = .init(testing.allocator);
            defer line.deinit();
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(4096));
            const req = try wire.readRequest(testing.allocator, line.written());
            defer req.deinit(testing.allocator);
            var out_buf: [512]u8 = undefined;
            var writer = stream.writer(s_io, &out_buf);
            try wire.writeDelivery(&writer.interface, .{ .message = .messages_dropped });
            try writer.interface.flush();
            line.clearRetainingCapacity();
            _ = try reader.interface.discardDelimiterInclusive('\n');
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(4096));
            const replay = try wire.readRequest(testing.allocator, line.written());
            defer replay.deinit(testing.allocator);
            try testing.expectEqualStrings("s1", replay.method.replay.agent);
            try testing.expectEqual(1, replay.method.replay.limit);
            try wire.writeDelivery(&writer.interface, .{ .message = .messages_dropped });
            try writer.interface.flush();
            line.clearRetainingCapacity();
            _ = try reader.interface.discardDelimiterInclusive('\n');
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(4096));
            const second = try wire.readRequest(testing.allocator, line.written());
            defer second.deinit(testing.allocator);
            try wire.writeDelivery(&writer.interface, .{ .message = .{ .response = .{
                .id = second.id,
                .outcome = .{ .result = .replay },
            } } });
            try wire.writeDelivery(&writer.interface, .{ .message = .{ .response = .{
                .id = replay.id,
                .outcome = .{ .result = .replay },
            } } });
            try wire.writeDelivery(&writer.interface, .{ .agent = "s1", .message = .{ .replay_started = .{} } });
            try wire.writeDelivery(&writer.interface, .{ .agent = "s1", .message = .{ .reply = .{
                .time = 1,
                .thinking = "",
                .text = "final",
            } } });
            try wire.writeDelivery(&writer.interface, .{ .agent = "s1", .message = .{ .replay_ended = .{} } });
            try wire.writeDelivery(&writer.interface, .{ .message = .{ .response = .{
                .id = req.id,
                .outcome = .{ .result = .subscribe },
            } } });
            try writer.interface.flush();
        }
    };

    var srv_future = try io.concurrent(Server.run, .{ io, &server });
    defer srv_future.cancel(io) catch {};

    const conn = try Conn.connect(testing.allocator, io, sock_path);
    defer conn.close();
    const status: protocol.Status = .{
        .session = .{ .id = "s1", .cwd = "/tmp" },
        .agents = &.{.{ .agent = .{
            .id = "s1",
            .parent = "",
            .call_id = "",
            .name = "root",
            .title = "",
            .cwd = "/tmp",
        } }},
    };
    var tracker: Tracker = try .init(arena_state.allocator(), status, "s1");
    const res = try conn.callTracking(
        testing.allocator,
        .{ .subscribe = .{ .agent = "s1", .stream = false } },
        &tracker,
        5000,
    );
    owned.deinit(testing.allocator, res);
    try srv_future.await(io);

    try testing.expectEqualStrings("final", tracker.check(.idle, false).?.reply_text);
}

fn serveMockStatus(io: Io, server: *Io.net.Server, answer: bool) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    if (!answer) {
        io.sleep(.fromSeconds(5), .awake) catch return;
        return;
    }
    var in_buf: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    var line: Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(4096));
    const req = try wire.readRequest(testing.allocator, line.written());
    defer req.deinit(testing.allocator);

    var out_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &out_buf);
    try wire.writeMessage(&writer.interface, .{ .response = .{
        .id = req.id,
        .outcome = .{ .result = .{ .status = .{
            .session = .{
                .id = "mock-1",
                .cwd = "/tmp",
                .title = "hello",
                .state = .idle,
                .jobs = 2,
            },
        } } },
    } });
    try writer.interface.flush();
}

test "Conn status, callRaw, and timeout work over a Unix socket" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    var server = try (try runtime.unixAddress(sock)).listen(io, .{});
    defer server.deinit(io);

    var ok_srv = try io.concurrent(serveMockStatus, .{ io, &server, true });
    defer _ = ok_srv.cancel(io) catch {};
    const info = try probeStatus(testing.allocator, io, sock, 2000);
    defer info.deinit(testing.allocator);
    try ok_srv.await(io);
    try testing.expectEqualStrings("mock-1", info.id);
    try testing.expectEqual(@as(u32, 2), info.jobs);

    var raw_srv = try io.concurrent(serveMockStatus, .{ io, &server, true });
    defer _ = raw_srv.cancel(io) catch {};
    const conn = try Conn.connect(testing.allocator, io, sock);
    defer conn.close();
    const raw = try conn.callRaw(arena, "status", null, 2000);
    try raw_srv.await(io);
    try testing.expect(std.mem.find(u8, raw, "\"mock-1\"") != null);

    var slow_srv = try io.concurrent(serveMockStatus, .{ io, &server, false });
    defer _ = slow_srv.cancel(io) catch {};
    const slow_conn = try Conn.connect(testing.allocator, io, sock);
    defer slow_conn.close();
    try testing.expectError(error.Timeout, slow_conn.status(testing.allocator, 40));
}

test "Tracker.apply removes a running job when job_started replaces it with a finished status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tracker: Tracker = try .init(
        arena_state.allocator(),
        .{ .session = .{ .id = "s", .cwd = "/" } },
        "s",
    );

    try tracker.apply(.{
        .message = .{ .job_started = .{ .id = "s/1", .agent = "s", .tool = "bash", .started_ms = 1 } },
    });
    try testing.expectEqual(@as(usize, 1), tracker.running_jobs.count());

    try tracker.apply(.{
        .message = .{ .job_started = .{
            .id = "s/1",
            .agent = "s",
            .tool = "bash",
            .started_ms = 1,
            .status = .completed,
        } },
    });
    try testing.expectEqual(@as(usize, 0), tracker.running_jobs.count());
}

test "turns are replayed page by page until there are enough, without the pages of other requests" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "pages.sock" });
    var server = try (try runtime.unixAddress(sock_path)).listen(io, .{});
    defer server.deinit(io);

    const Server = struct {
        const texts = [_][]const u8{ "one", "two", "three" };

        fn run(s_io: Io, srv: *Io.net.Server) !void {
            for (0..2) |_| try serve(s_io, srv);
        }

        fn serve(s_io: Io, srv: *Io.net.Server) !void {
            const stream = try srv.accept(s_io);
            defer stream.close(s_io);
            var in_buf: [4096]u8 = undefined;
            var reader = stream.reader(s_io, &in_buf);
            var out_buf: [512]u8 = undefined;
            var writer = stream.writer(s_io, &out_buf);
            var line: Io.Writer.Allocating = .init(testing.allocator);
            defer line.deinit();
            while (true) {
                line.clearRetainingCapacity();
                _ = reader.interface.streamDelimiter(&line.writer, '\n') catch return;
                reader.interface.toss(1);
                const request = try wire.readRequest(testing.allocator, line.written());
                defer request.deinit(testing.allocator);
                switch (request.method) {
                    .replay => |replay| {
                        const at: u32 = replay.to orelse texts.len - 1;
                        const page: protocol.ReplayPage = .{ .from = at, .to = at, .last = texts.len - 1 };
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .replay_started = .{} } });
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .replay_ended = .{} } });
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .response = .{
                            .id = request.id,
                            .outcome = .{ .result = .replay },
                        } } });
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .replay_started = page } });
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .user_message = .{
                            .text = texts[at],
                        } } });
                        try wire.writeDelivery(&writer.interface, .{ .message = .{ .replay_ended = page } });
                    },
                    else => try wire.writeDelivery(&writer.interface, .{ .message = .{ .response = .{
                        .id = request.id,
                        .outcome = .{ .result = .subscribe },
                    } } }),
                }
                try writer.interface.flush();
            }
        }
    };
    var served = try io.concurrent(Server.run, .{ io, &server });
    defer served.cancel(io) catch {};

    inline for (.{ .{ 2, &.{ "two", "three" } }, .{ 0, &.{ "one", "two", "three" } } }) |case| {
        const conn = try Conn.connect(testing.allocator, io, sock_path);
        defer conn.close();
        const turns = try replayTurns(testing.allocator, arena, conn, "s1", case[0], false, 5000);
        const expected: []const []const u8 = case[1];
        try testing.expectEqual(expected.len, turns.len);
        for (expected, turns) |text, turn| try testing.expectEqualStrings(text, turn.text);
    }
}

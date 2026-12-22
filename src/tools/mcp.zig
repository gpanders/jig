//! Model Context Protocol servers as a source of tools. Supports Streamable
//! HTTP (with OAuth 2.1 PKCE) and stdio transports. Tools are prefixed as
//! `<server>__<tool>`.

const std = @import("std");
const auth = @import("../providers/auth.zig");
const config = @import("../providers/config.zig");
const http_client = @import("../net/http.zig");
const oauth = @import("../net/oauth.zig");
const owned = @import("../base/owned.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const tools = @import("tools.zig");
const registry = @import("registry.zig");
const sse = @import("../net/sse.zig");
const helpers = @import("../testing.zig");
const tripwire = @import("../base/tripwire.zig");
const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/Locked.zig").Locked;
const Signals = @import("../base/Signals.zig");
const Pending = @import("../base/pending.zig").Pending;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tool = tools.Tool;

const cancel_wait: Io.Duration = .fromSeconds(2);
const refresh_timeout: Io.Duration = .fromSeconds(30);
const max_tool_pages: u32 = 100;
const refresh_skew_ms: i64 = 60_000;
const max_stdio_line: usize = 64 * 1024 * 1024;
const max_stderr_tail: usize = 4096;
const max_restart_failures: u32 = 3;

const Diagnostics = oauth.Diagnostics;

fn failHttp(diagnostics: *Diagnostics, comptime fmt: []const u8, args: anytype) error{Http} {
    return diagnostics.failWith(error.Http, fmt, args);
}

/// Encodes as `{}`, which an empty tuple does not.
const Empty = struct {};

/// The protocol version that jig requests with `initialize`.
const session_version = "2025-11-25";
/// The first protocol version without `initialize` or sessions.
const stateless_version = "2026-07-28";

const client_info: struct { name: []const u8, version: []const u8 } = .{ .name = "jig", .version = "0" };

/// The `_meta` of each request to a server that uses `stateless_version`.
const request_meta: struct {
    @"io.modelcontextprotocol/protocolVersion": []const u8 = stateless_version,
    @"io.modelcontextprotocol/clientInfo": @TypeOf(client_info) = client_info,
    @"io.modelcontextprotocol/clientCapabilities": Empty = .{},
} = .{};

/// Error codes of `stateless_version`.
const RpcError = enum(i64) {
    header_mismatch = -32020,
    missing_client_capability = -32021,
    unsupported_protocol_version = -32022,
    _,
};

pub const OAuthConfig = oauth.ClientConfig;

pub const SandboxMode = union(enum) {
    inherit,
    disabled,
    rules: sandbox.Spec,
};

pub const HttpTransport = struct {
    url: []const u8,
    headers: []const config.Header = &.{},
    oauth: OAuthConfig = .{},
};

pub const StdioTransport = struct {
    command: []const []const u8,
    env: []const config.Header = &.{},
    cwd: ?[]const u8 = null,
    sandbox: SandboxMode = .inherit,
};

pub const Transport = union(enum) {
    http: HttpTransport,
    stdio: StdioTransport,
};

/// One server configured in `jig.mcp`.
pub const Server = struct {
    name: []const u8,
    transport: Transport,
    /// Raw server tool names to expose. Null keeps all tools.
    tools: ?[]const []const u8 = null,
    /// Where this server's tools are offered to the model.
    visibility: tools.Visibility = .lua,
    collapse: bool = true,
    /// Short summary of what this server provides. Overrides the server's `instructions`.
    description: ?[]const u8 = null,
    /// Opaque UI icon name inherited by every tool registered from this server.
    icon: ?[]const u8 = null,
};

/// The servers of a core and their tools. Must outlive every user of its tools.
pub const Servers = struct {
    gpa: Allocator,
    io: Io,
    connections: []Connection,
    auth_path: ?[]const u8 = null,
    login_timeout: Io.Duration = .fromSeconds(300),
    shutdown_wait: Io.Duration = .fromSeconds(2),
    discover_timeout: Io.Duration = .fromSeconds(10),
    cwd: []const u8 = "",
    sandbox: ?*const sandbox.Sandbox = null,
    signals: Signals = .os,
    /// Guards the state of each connection.
    lock: Locked(void) = .init({}),
    /// Serializes interactive OAuth login flows so only one prompts at a time.
    auth_lock: Locked(void) = .init({}),
    connecting: Io.Group = .init,
    /// Set once no server is connecting.
    settled: Latch = .{},
    notify: ?tools.Notify = null,

    pub const Options = struct {
        auth_path: ?[]const u8 = null,
        login_timeout: Io.Duration = .fromSeconds(300),
        shutdown_wait: Io.Duration = .fromSeconds(2),
        /// Time an HTTP server has to reply to `server/discover` before jig sends `initialize`.
        discover_timeout: Io.Duration = .fromSeconds(10),
        cwd: []const u8 = "",
        sandbox: ?*const sandbox.Sandbox = null,
        /// Stops stdio servers.
        signals: Signals = .os,
    };

    const init_tw = tripwire.Module(enum {
        dupe_auth_path,
        dupe_cwd,
        init_connection,
    }, Allocator.Error);

    /// Expands URLs, headers, and env vars with `env`. Config errors are
    /// reported as notices when `start` runs.
    pub fn init(
        gpa: Allocator,
        io: Io,
        servers: []const Server,
        env: *const std.process.Environ.Map,
        options: Options,
    ) !*Servers {
        const self = try gpa.create(Servers);
        errdefer gpa.destroy(self);
        const connections = try gpa.alloc(Connection, servers.len);
        var made: usize = 0;
        errdefer {
            for (connections[0..made]) |*connection| connection.deinit();
            gpa.free(connections);
        }
        try init_tw.check(.dupe_auth_path);
        const auth_path = if (options.auth_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (auth_path) |p| gpa.free(p);
        try init_tw.check(.dupe_cwd);
        const cwd = if (options.cwd.len > 0) try gpa.dupe(u8, options.cwd) else "";
        errdefer if (cwd.len > 0) gpa.free(cwd);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .connections = connections,
            .auth_path = auth_path,
            .login_timeout = options.login_timeout,
            .shutdown_wait = options.shutdown_wait,
            .discover_timeout = options.discover_timeout,
            .cwd = cwd,
            .sandbox = options.sandbox,
            .signals = options.signals,
        };
        for (servers, connections) |server, *connection| {
            try init_tw.check(.init_connection);
            try connection.init(self, server, env);
            made += 1;
        }
        return self;
    }

    /// Connects to each server in the background. `notify` receives errors and
    /// login prompts.
    pub fn start(self: *Servers, notify: ?tools.Notify) void {
        self.notify = notify;
        for (self.connections) |*connection| {
            self.connecting.concurrent(self.io, Connection.connect, .{connection}) catch {
                connection.fail("cannot start a task");
            };
        }
    }

    /// Stops background tasks and terminates stdio child processes.
    pub fn stop(self: *Servers) void {
        for (self.connections) |*connection| {
            if (connection.stdio) |*st| st.stop();
        }
        self.connecting.cancel(self.io);
        self.notify = null;
    }

    pub fn deinit(self: *Servers) void {
        self.stop();
        for (self.connections) |*connection| connection.deinit();
        self.gpa.free(self.connections);
        if (self.auth_path) |p| self.gpa.free(p);
        if (self.cwd.len > 0) self.gpa.free(self.cwd);
        self.gpa.destroy(self);
    }

    /// The tools of the servers, for a registry.
    pub fn dynamic(self: *Servers) registry.Dynamic {
        return .{ .ctx = self, .list = list, .settle = settle, .lookup = lookup };
    }

    fn lookup(ctx: *anyopaque, name: []const u8, match: registry.Dynamic.Match) ?*const Tool {
        const self: *Servers = @ptrCast(@alignCast(ctx));
        const guard = self.lock.lock(self.io);
        defer guard.unlock(self.io);
        for (self.connections) |*connection| {
            if (connection.state != .ready or connection.tools.len == 0) continue;
            switch (match) {
                .exact => if (connection.by_name.get(name)) |tool| return tool,
                .namespace => if (std.mem.eql(u8, connection.prefix, name)) return &connection.tools[0],
            }
        }
        return null;
    }

    fn list(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const *const Tool {
        const self: *Servers = @ptrCast(@alignCast(ctx));
        const guard = self.lock.lock(self.io);
        defer guard.unlock(self.io);
        var found: std.ArrayList(*const Tool) = .empty;
        for (self.connections) |*connection| {
            if (connection.state != .ready) continue;
            for (connection.tools) |*tool| try found.append(arena, tool);
        }
        return found.items;
    }

    /// Waits until no server is still connecting, `timeout` is over, or
    /// `abort` is set.
    fn settle(ctx: *anyopaque, abort: *Latch, timeout: Io.Duration) void {
        const self: *Servers = @ptrCast(@alignCast(ctx));
        var wake: Io.Event = .unset;
        var on_abort: Latch.Listener = .{ .event = &wake };
        var on_settled: Latch.Listener = .{ .event = &wake };
        abort.listen(self.io, &on_abort);
        defer abort.unlisten(self.io, &on_abort);
        self.settled.listen(self.io, &on_settled);
        defer self.settled.unlisten(self.io, &on_settled);
        if (!self.anyConnecting()) return;
        const limit: Io.Timeout = .{ .duration = .{ .raw = timeout, .clock = .awake } };
        const deadline = limit.toDeadline(self.io);
        while (!wake.isSet()) {
            wake.waitTimeout(self.io, deadline) catch |err| switch (err) {
                error.Canceled => return,
                // A spurious wakeup also reports a timeout.
                error.Timeout => if (deadline.toDurationFromNow(self.io)) |left| {
                    if (left.raw.nanoseconds <= 0) {
                        return;
                    }
                },
            };
        }
    }

    fn anyConnecting(self: *Servers) bool {
        const guard = self.lock.lock(self.io);
        defer guard.unlock(self.io);
        for (self.connections) |*connection| {
            if (connection.state == .connecting) return true;
        }
        return false;
    }
};

const StoredToken = struct {
    arena_state: std.heap.ArenaAllocator,
    stored: oauth.Grant,

    fn init(gpa: Allocator, src: oauth.Grant) Allocator.Error!StoredToken {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const stored = try owned.dupe(arena_state.allocator(), src);
        return .{ .arena_state = arena_state, .stored = stored };
    }

    fn deinit(self: *StoredToken) void {
        self.arena_state.deinit();
        self.* = undefined;
    }
};

const StdioClient = struct {
    owner: *Servers,
    name: []const u8,
    command: []const []const u8,
    env: std.process.Environ.Map,
    extra_env: []const config.Header,
    cwd: []const u8,
    sandbox_mode: SandboxMode,
    write_lock: Locked(void) = .init({}),
    restart_lock: Locked(void) = .init({}),
    state: Locked(State) = .init(.{}),
    consecutive_failures: u32 = 0,
    pending: Pending(u64, ?[]u8) = .{},
    tasks: Io.Group = .init,

    const State = struct {
        running: bool = false,
        closed: bool = false,
        child: ?std.process.Child = null,
        stdin: ?Io.File = null,
        stderr_tail: [max_stderr_tail]u8 = undefined,
        stderr_len: usize = 0,
    };

    fn deinit(self: *StdioClient) void {
        self.stop();
        self.pending.deinit(self.owner.gpa);
        self.* = undefined;
    }

    fn spawn(self: *StdioClient, diagnostics: *Diagnostics) !void {
        const io = self.owner.io;
        var scratch_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var child = self.spawnChild(scratch, diagnostics) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Http => return error.Http,
            else => return failHttp(diagnostics, "cannot start stdio MCP server: {t}", .{err}),
        };
        const stdin = child.stdin.?;
        const stdout = child.stdout.?;
        const stderr = child.stderr.?;
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;

        const aborted_by_stop = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            if (guard.value.closed) break :blk true;
            guard.value.child = child;
            guard.value.stdin = stdin;
            guard.value.stderr_len = 0;
            break :blk false;
        };
        if (aborted_by_stop) {
            stdin.close(io);
            stdout.close(io);
            stderr.close(io);
            stopChild(io, self.owner.signals, &child, self.owner.shutdown_wait);
            return failHttp(diagnostics, "stdio server closed", .{});
        }
        self.tasks.concurrent(io, stdoutReader, .{ self, stdout }) catch {
            stdout.close(io);
            stderr.close(io);
            self.terminateCurrent();
            return failHttp(diagnostics, "cannot start stdio reader task", .{});
        };
        self.tasks.concurrent(io, stderrReader, .{ self, stderr }) catch {
            stderr.close(io);
            self.terminateCurrent();
            return failHttp(diagnostics, "cannot start stderr drain task", .{});
        };
        const closed_during_start = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            if (guard.value.closed) break :blk true;
            guard.value.running = true;
            break :blk false;
        };
        if (closed_during_start) {
            self.terminateCurrent();
            return failHttp(diagnostics, "stdio server closed", .{});
        }
    }

    fn spawnChild(self: *StdioClient, arena: Allocator, diagnostics: *Diagnostics) !std.process.Child {
        const io = self.owner.io;
        const effective_cwd = if (self.cwd.len == 0)
            self.owner.cwd
        else if (Io.Dir.path.isAbsolute(self.cwd) or self.owner.cwd.len == 0)
            self.cwd
        else
            try Io.Dir.path.join(arena, &.{ self.owner.cwd, self.cwd });
        var env_map: std.process.Environ.Map = undefined;
        var sb_policy: ?sandbox.Policy = null;
        var sb_profile: []const u8 = "";
        if (self.owner.sandbox != null and self.sandbox_mode != .disabled) {
            const sb = self.owner.sandbox.?;
            var policy = sb.policy;
            if (self.sandbox_mode == .rules) {
                const places = sb.places orelse return failHttp(diagnostics, "sandbox places unavailable", .{});
                var problems: std.ArrayList([]const u8) = .empty;
                policy = try sandbox.buildFor(arena, io, sb.specs, self.sandbox_mode.rules, places, &problems);
                if (self.owner.notify) |notify| {
                    for (problems.items) |text| notify.send(notify.ctx, .err, text);
                }
            } else {
                // MCP servers do not get the shim directory on PATH, so strip shim rules.
                policy.shims = null;
                policy.blocked_exec = &.{};
            }
            if (sandbox.supported) sb_profile = try policy.profile(arena);
            sb_policy = policy;
            env_map = .init(arena);
            for (self.env.keys(), self.env.values()) |k, v| {
                if (policy.passes(k) and !std.mem.eql(u8, k, sandbox.call_variable)) try env_map.put(k, v);
            }
        } else {
            env_map = try self.env.clone(arena);
        }
        for (self.extra_env) |entry| try env_map.put(entry.name, entry.value);

        const options: std.process.SpawnOptions = .{
            .argv = self.command,
            .cwd = if (effective_cwd.len > 0) .{ .path = effective_cwd } else .inherit,
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        };
        if (sandbox.supported and sb_policy != null) {
            if (self.owner.sandbox.?.launcher) |launcher| {
                const tagged_profile = try sandbox.tagged(arena, sb_profile, "mcp");
                return sandbox.spawn(arena, io, launcher, tagged_profile, options);
            }
        }
        return std.process.spawn(io, options);
    }

    fn writeLine(self: *StdioClient, line: []const u8) !void {
        const io = self.owner.io;
        const write_guard = self.write_lock.lock(io);
        defer write_guard.unlock(io);
        const stdin = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            break :blk guard.value.stdin orelse return error.Disconnected;
        };
        try stdin.writeStreamingAll(io, line);
        try stdin.writeStreamingAll(io, "\n");
    }

    fn request(
        self: *StdioClient,
        arena: Allocator,
        id: u64,
        body: []const u8,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
    ) !std.json.Value {
        const io = self.owner.io;
        var waiter: Pending(u64, ?[]u8).Waiter = .{};
        {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            if (!guard.value.running or guard.value.closed) {
                return failHttp(diagnostics, "stdio server disconnected", .{});
            }
            try self.pending.put(self.owner.gpa, io, id, &waiter);
        }
        defer if (self.pending.remove(io, id, &waiter)) |maybe_raw| {
            if (maybe_raw) |buf| self.owner.gpa.free(buf);
        };
        self.writeLine(body) catch return failHttp(diagnostics, "stdio server disconnected", .{});

        const ends: []const *const Latch = if (abort) |latch| &.{latch} else &.{};
        const result = self.pending.wait(io, id, &waiter, ends);
        const maybe_raw = result.value orelse {
            self.sendCancel(arena, id);
            return error.Aborted;
        };
        const raw = maybe_raw orelse return failHttp(diagnostics, "stdio server disconnected", .{});
        defer self.owner.gpa.free(raw);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failHttp(diagnostics, "stdio server sent invalid JSON", .{}),
        };
    }

    fn sendCancel(self: *StdioClient, arena: Allocator, id: u64) void {
        const body = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .method = "notifications/cancelled",
            .params = .{ .requestId = id, .reason = "the user interrupted" },
        }, .{}) catch return;
        // ziglint-ignore: Z026
        self.writeLine(body) catch {};
    }

    fn stdoutReader(self: *StdioClient, stdout: Io.File) void {
        const io = self.owner.io;
        defer stdout.close(io);
        var read_buf: [8192]u8 = undefined;
        var reader = stdout.readerStreaming(io, &read_buf);
        var line: Io.Writer.Allocating = .init(self.owner.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = reader.interface.streamDelimiterLimit(
                &line.writer,
                '\n',
                .limited(max_stdio_line),
            ) catch break;
            _ = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => {
                    if (line.written().len > 0) self.dispatchLine(line.written());
                    break;
                },
                else => break,
            };
            self.dispatchLine(line.written());
        }
        self.markDisconnected();
    }

    fn dispatchLine(self: *StdioClient, raw: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, raw, "\r");
        if (trimmed.len == 0) return;
        var scratch_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const doc = std.json.parseFromSliceLeaky(std.json.Value, scratch, trimmed, .{}) catch return;
        if (doc != .object) return;

        // Dispatch replies asynchronously so stdoutReader never blocks on write_lock.
        if (doc.object.get("method")) |method_val| if (doc.object.get("id")) |id_val| {
            const reply = if (method_val == .string and std.mem.eql(u8, method_val.string, "ping"))
                std.json.Stringify.valueAlloc(
                    self.owner.gpa,
                    .{ .jsonrpc = "2.0", .id = id_val, .result = Empty{} },
                    .{},
                ) catch return
            else
                std.json.Stringify.valueAlloc(
                    self.owner.gpa,
                    .{ .jsonrpc = "2.0", .id = id_val, .@"error" = .{ .code = -32601, .message = "method not found" } },
                    .{},
                ) catch return;
            self.tasks.concurrent(self.owner.io, sendReplyLine, .{ self, reply }) catch {
                self.owner.gpa.free(reply);
            };
            return;
        };

        const id_val = doc.object.get("id") orelse return;
        const id: u64 = switch (id_val) {
            .integer => |n| if (n >= 0) @intCast(n) else return,
            .string => |s| std.fmt.parseInt(u64, s, 10) catch return,
            else => return,
        };
        const io = self.owner.io;
        const copy: ?[]u8 = self.owner.gpa.dupe(u8, trimmed) catch null;
        if (!self.pending.complete(io, id, copy)) {
            if (copy) |buf| self.owner.gpa.free(buf);
        }
    }

    fn sendReplyLine(self: *StdioClient, line: []u8) void {
        defer self.owner.gpa.free(line);
        // ziglint-ignore: Z026
        self.writeLine(line) catch {};
    }

    fn stderrReader(self: *StdioClient, stderr: Io.File) void {
        const io = self.owner.io;
        defer stderr.close(io);
        var buf: [2048]u8 = undefined;
        while (true) {
            const n = stderr.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            const state = guard.value;
            const chunk = buf[0..n];
            const take = chunk[chunk.len - @min(chunk.len, max_stderr_tail) ..];
            const keep = @min(state.stderr_len, max_stderr_tail - take.len);
            if (keep > 0 and keep < state.stderr_len) {
                @memmove(state.stderr_tail[0..keep], state.stderr_tail[state.stderr_len - keep .. state.stderr_len]);
            }
            @memcpy(state.stderr_tail[keep..][0..take.len], take);
            state.stderr_len = keep + take.len;
        }
        self.emitStderrNotice();
    }

    /// Reports buffered server stderr to the user when a stdio process exits
    /// unexpectedly, keeping stderr out of tool results sent to the model.
    fn emitStderrNotice(self: *StdioClient) void {
        const notify = self.owner.notify orelse return;
        const io = self.owner.io;
        var raw_buf: [512]u8 = undefined;
        const tail_len = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            const state = guard.value;
            if (state.closed) return;
            const trimmed = std.mem.trim(u8, state.stderr_tail[0..state.stderr_len], &std.ascii.whitespace);
            state.stderr_len = 0;
            if (trimmed.len == 0) return;
            const keep = trimmed[trimmed.len - @min(trimmed.len, raw_buf.len) ..];
            @memcpy(raw_buf[0..keep.len], keep);
            break :blk keep.len;
        };
        var msg_buf: [640]u8 = undefined;
        var writer: Io.Writer = .fixed(&msg_buf);
        // ziglint-ignore: Z026
        writer.print("MCP server {s} stderr: {f}", .{ self.name, std.unicode.fmtUtf8(raw_buf[0..tail_len]) }) catch {};
        notify.send(notify.ctx, .err, writer.buffered());
    }

    fn failPendingLocked(self: *StdioClient, state: *State) void {
        state.running = false;
        self.pending.completeAll(self.owner.io, null);
    }

    fn markDisconnected(self: *StdioClient) void {
        const io = self.owner.io;
        var child_opt = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            self.failPendingLocked(guard.value);
            const c = guard.value.child;
            guard.value.child = null;
            break :blk c;
        };
        const closed_stdin = blk: {
            const write_guard = self.write_lock.tryLock() orelse break :blk false;
            defer write_guard.unlock(io);
            if (self.takeStdin(io)) |stdin| stdin.close(io);
            break :blk true;
        };
        if (child_opt) |*child| stopChild(io, self.owner.signals, child, self.owner.shutdown_wait);
        if (!closed_stdin) {
            const write_guard = self.write_lock.lock(io);
            defer write_guard.unlock(io);
            if (self.takeStdin(io)) |stdin| stdin.close(io);
        }
    }

    fn stop(self: *StdioClient) void {
        const io = self.owner.io;
        {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            guard.value.closed = true;
        }
        self.terminateCurrent();
    }

    fn terminateCurrent(self: *StdioClient) void {
        self.markDisconnected();
        self.tasks.cancel(self.owner.io);
    }

    fn takeStdin(self: *StdioClient, io: Io) ?Io.File {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        const s = guard.value.stdin;
        guard.value.stdin = null;
        return s;
    }

    /// Waits for `child` to exit after stdin closes, escalating to SIGTERM then
    /// SIGKILL without canceling `Child.wait` so the child is always reaped.
    fn stopChild(io: Io, signals: Signals, child: *std.process.Child, wait_dur: Io.Duration) void {
        const pid = child.id orelse return;
        const Done = union(enum) {
            exited: std.process.Child.WaitError!std.process.Child.Term,
            tick: Io.Cancelable!void,
        };
        var buf: [2]Done = undefined;
        var select: Io.Select(Done) = .init(io, &buf);
        defer select.cancelDiscard();
        select.concurrent(.exited, std.process.Child.wait, .{ child, io }) catch {
            killAndReap(io, signals, child, pid);
            return;
        };
        var stage: u2 = 0;
        select.concurrent(.tick, Io.sleep, .{ io, wait_dur, .awake }) catch {
            signalGroup(signals, pid, .kill);
            stage = 2;
        };
        for (0..3) |_| {
            const done = select.await() catch {
                select.cancelDiscard();
                killAndReap(io, signals, child, pid);
                return;
            };
            switch (done) {
                .exited => return,
                .tick => if (stage == 0) {
                    signalGroup(signals, pid, .term);
                    stage = 1;
                    select.concurrent(.tick, Io.sleep, .{ io, wait_dur, .awake }) catch {
                        signalGroup(signals, pid, .kill);
                        stage = 2;
                    };
                } else if (stage == 1) {
                    signalGroup(signals, pid, .kill);
                    stage = 2;
                },
            }
        }
        select.cancelDiscard();
        killAndReap(io, signals, child, pid);
    }

    fn killAndReap(io: Io, signals: Signals, child: *std.process.Child, pid: std.process.Child.Id) void {
        if (child.id == null) return;
        const prior = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prior);
        signalGroup(signals, pid, .kill);
        // ziglint-ignore: Z026
        _ = child.wait(io) catch {};
    }

    fn signalGroup(signals: Signals, pid: std.process.Child.Id, signal: Signals.Signal) void {
        // ziglint-ignore: Z026
        signals.send(.{ .group = pid }, signal) catch {};
    }
};

const Connection = struct {
    owner: *Servers,
    /// Owns the expanded config, the session and the tools.
    arena_state: std.heap.ArenaAllocator,
    name: []const u8,
    url: ?[]const u8 = null,
    resource_key: ?[]const u8 = null,
    uri: ?std.Uri = null,
    headers: []const std.http.Header = &.{},
    has_static_auth: bool = false,
    oauth_cfg: OAuthConfig = .{},
    stdio: ?StdioClient = null,
    keep: ?[]const []const u8 = null,
    visibility: tools.Visibility = .lua,
    collapse: bool = true,
    description: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    /// Why the config cannot be used, before it connects.
    problem: ?[]const u8 = null,
    client: http_client.Client,
    /// Guarded by `Servers.lock`.
    state: State = .connecting,
    /// Allocated on `owner.gpa`.
    session: Locked(?[]const u8) = .init(null),
    /// Held while a new session starts after the server lost the old one.
    renew_lock: Locked(void) = .init({}),
    /// Backed by its own arena.
    auth: Locked(TokenState) = .init(.{}),
    protocol: Protocol = .{ .session = session_version },
    tools: []Tool = &.{},
    by_name: std.StringHashMapUnmanaged(*const Tool) = .empty,
    prefix: []const u8,
    remotes: []Remote = &.{},
    next_id: std.atomic.Value(u64) = .init(1),

    const State = enum { connecting, authorizing, ready, failed };

    const Protocol = union(enum) {
        /// `initialize` starts a session. Holds the version that the server chose.
        session: []const u8,
        /// Each request carries `stateless_version` and stands alone.
        stateless,

        fn version(self: Protocol) []const u8 {
            return switch (self) {
                .session => |chosen| chosen,
                .stateless => stateless_version,
            };
        }
    };

    /// One JSON-RPC message to POST.
    const Message = struct {
        body: []const u8,
        /// Null for a notification.
        id: ?u64 = null,
        headers: []const std.http.Header = &.{},
        timeout: ?Io.Duration = null,
    };

    const RequestOptions = struct {
        abort: ?*Latch = null,
        /// Sent only with `stateless_version`.
        headers: []const std.http.Header = &.{},
        /// Whether to renew a lost session or start a new login when the server requires it.
        mid_session: bool = false,
        /// Applies only to HTTP.
        timeout: ?Io.Duration = null,
    };

    const TokenState = struct {
        token: ?StoredToken = null,
        refresh_failed: bool = false,
    };

    fn init(self: *Connection, owner: *Servers, server: Server, env: *const std.process.Environ.Map) !void {
        self.* = .{
            .owner = owner,
            .arena_state = .init(owner.gpa),
            .name = undefined,
            .prefix = undefined,
            .visibility = server.visibility,
            .collapse = server.collapse,
            .client = .{ .allocator = owner.gpa, .io = owner.io },
        };
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        if (env.get("SSL_CERT_FILE")) |path| if (path.len > 0) {
            self.client.ssl_cert_file = try arena.dupe(u8, path);
        };
        self.name = try arena.dupe(u8, server.name);
        self.prefix = try namespace(arena, server.name);
        if (server.description) |desc| {
            const trimmed = std.mem.trim(u8, desc, " \t\r\n");
            if (trimmed.len > 0) self.description = try arena.dupe(u8, trimmed);
        }
        if (server.icon) |icon| {
            const trimmed = std.mem.trim(u8, icon, " \t\r\n");
            if (trimmed.len > 0) self.icon = try arena.dupe(u8, trimmed);
        }
        if (server.tools) |names| self.keep = try owned.dupe(arena, names);
        switch (server.transport) {
            .http => |http| try self.initHttp(arena, http, env),
            .stdio => |stdio_cfg| try self.initStdio(arena, stdio_cfg, env),
        }
    }

    fn initHttp(
        self: *Connection,
        arena: Allocator,
        http: HttpTransport,
        env: *const std.process.Environ.Map,
    ) !void {
        var missing: []const u8 = undefined;
        const url = config.expand(arena, http.url, env, &missing) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotSet => {
                self.problem = try arena.print("its url needs ${{{s}}}, which is not set", .{missing});
                return;
            },
        };
        const valid_url = config.httpUrl(url) catch {
            self.problem = "its url is not valid";
            return;
        };
        const duped_url = try arena.dupe(u8, valid_url);
        self.url = duped_url;
        self.resource_key = oauth.canonicalResource(arena, duped_url) catch null;
        self.uri = std.Uri.parse(duped_url) catch {
            self.problem = "its url is not valid";
            return;
        };
        const headers = try arena.alloc(std.http.Header, http.headers.len);
        for (headers, http.headers) |*header, given| {
            if (!http_client.isToken(given.name)) {
                self.problem = "a header name is not valid";
                return;
            }
            const value = config.expand(arena, given.value, env, &missing) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotSet => {
                    self.problem = try arena.print(
                        "its header {s} needs ${{{s}}}, which is not set",
                        .{ given.name, missing },
                    );
                    return;
                },
            };
            if (!http_client.isValue(value)) {
                self.problem = try arena.print("the value of its header {s} is not valid", .{given.name});
                return;
            }
            if (std.ascii.eqlIgnoreCase(given.name, "authorization")) self.has_static_auth = true;
            header.* = .{ .name = try arena.dupe(u8, given.name), .value = try arena.dupe(u8, value) };
        }
        self.headers = headers;

        var oauth_cfg: OAuthConfig = .{};
        if (http.oauth.client_id) |id| oauth_cfg.client_id = try arena.dupe(u8, id);
        if (http.oauth.client_secret) |raw_secret| {
            const expanded = config.expand(arena, raw_secret, env, &missing) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotSet => {
                    self.problem = try arena.print(
                        "its oauth.client_secret needs ${{{s}}}, which is not set",
                        .{missing},
                    );
                    return;
                },
            };
            oauth_cfg.client_secret = try arena.dupe(u8, expanded);
        }
        if (http.oauth.scopes.len > 0) oauth_cfg.scopes = try owned.dupe(arena, http.oauth.scopes);
        self.oauth_cfg = oauth_cfg;
    }

    fn initStdio(
        self: *Connection,
        arena: Allocator,
        stdio_cfg: StdioTransport,
        env: *const std.process.Environ.Map,
    ) !void {
        if (stdio_cfg.command.len == 0) {
            self.problem = "its command is empty";
            return;
        }
        const argv = try owned.dupe(arena, stdio_cfg.command);
        var missing: []const u8 = undefined;
        const extra = try arena.alloc(config.Header, stdio_cfg.env.len);
        for (extra, stdio_cfg.env) |*slot, entry| {
            const val = config.expand(arena, entry.value, env, &missing) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotSet => {
                    self.problem = try arena.print(
                        "its env {s} needs ${{{s}}}, which is not set",
                        .{ entry.name, missing },
                    );
                    return;
                },
            };
            slot.* = .{ .name = try arena.dupe(u8, entry.name), .value = try arena.dupe(u8, val) };
        }
        const cwd = if (stdio_cfg.cwd) |c| try arena.dupe(u8, c) else "";
        const cloned_env = try env.clone(arena);
        self.stdio = .{
            .owner = self.owner,
            .name = self.name,
            .command = argv,
            .env = cloned_env,
            .extra_env = extra,
            .cwd = cwd,
            .sandbox_mode = try owned.dupe(arena, stdio_cfg.sandbox),
        };
    }

    fn deinit(self: *Connection) void {
        if (self.stdio) |*st| st.deinit();
        if (self.session.inner) |session| self.owner.gpa.free(session);
        if (self.auth.inner.token) |*tok| tok.deinit();
        self.client.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn notify(self: *Connection, kind: tools.Notify.Level, comptime fmt: []const u8, args: anytype) void {
        const target = self.owner.notify orelse return;
        var buffer: [2048]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        writer.print(fmt, args) catch {}; // ziglint-ignore: Z026
        const text = if (writer.end > 0)
            writer.buffered()
        else if (kind == .err)
            "an MCP server error occurred"
        else
            return;
        target.send(target.ctx, kind, text);
    }

    fn notifyBundle(self: *const Connection, kind: tools.Notify.Level, content_bundle: tools.content.Bundle) void {
        const target = self.owner.notify orelse return;
        target.bundle(kind, content_bundle, null);
    }

    fn fail(self: *Connection, why: []const u8) void {
        self.notify(.err, "the MCP server {s} cannot be used: {s}", .{ self.name, why });
        self.enter(.failed);
    }

    /// Wakes `settle` when the last server stops connecting.
    fn enter(self: *Connection, state: State) void {
        const owner = self.owner;
        const guard = owner.lock.lock(owner.io);
        defer guard.unlock(owner.io);
        self.state = state;
        for (owner.connections) |*connection| {
            if (connection.state == .connecting) return;
        }
        owner.settled.set(owner.io);
    }

    fn connect(self: *Connection) void {
        if (self.problem) |why| return self.fail(why);
        var diagnostics: Diagnostics = .{};
        if (self.stdio) |*st| {
            st.spawn(&diagnostics) catch |err| {
                return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err));
            };
            var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
            defer scratch.deinit();
            var ignored: ?oauth.Challenge = null;
            self.handshake(&diagnostics, scratch.allocator(), &ignored) catch |err| switch (err) {
                error.Canceled => return,
                else => return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err)),
            };
            return self.enter(.ready);
        }
        if (!self.has_static_auth) self.loadStoredToken();
        var challenge_arena: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer challenge_arena.deinit();
        var challenge: ?oauth.Challenge = null;
        self.handshake(&diagnostics, challenge_arena.allocator(), &challenge) catch |err| switch (err) {
            error.Canceled => return,
            error.Unauthorized => {
                if (!self.has_static_auth) return self.authorizeAndConnect(challenge);
                return self.fail(if (diagnostics.len > 0) diagnostics.message() else "unauthorized");
            },
            else => return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err)),
        };
        self.enter(.ready);
    }

    fn loadStoredToken(self: *Connection) void {
        const auth_path = self.owner.auth_path orelse return;
        const key = self.resource_key orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer arena_state.deinit();
        const store = auth.load(arena_state.allocator(), self.owner.io, auth_path) catch return;
        const stored = if (store.map.get(key)) |stored| switch (stored.kind) {
            .oauth => |o| o,
            else => return,
        } else return;
        const token = StoredToken.init(self.owner.gpa, stored) catch return;
        const guard = self.auth.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        if (guard.value.token) |*old| old.deinit();
        guard.value.token = token;
        guard.value.refresh_failed = false;
    }

    fn authorizeAndConnect(self: *Connection, challenge: ?oauth.Challenge) void {
        // Move out of `.connecting` immediately so `settle()` does not block chat
        // while waiting for the user to click the login URL.
        self.enter(.authorizing);
        var oauth_diag: Diagnostics = .{};
        self.runInteractiveLogin(challenge, &oauth_diag) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => {
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(
                    &buf,
                    "login timed out; run `jig auth login mcp:{s}`",
                    .{self.name},
                ) catch "login timed out; run `jig auth login`";
                return self.fail(msg);
            },
            else => return self.fail(if (oauth_diag.len > 0) oauth_diag.message() else @errorName(err)),
        };
        var diagnostics: Diagnostics = .{};
        var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch.deinit();
        var ignored: ?oauth.Challenge = null;
        self.handshake(&diagnostics, scratch.allocator(), &ignored) catch |err| switch (err) {
            error.Canceled => return,
            else => return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err)),
        };
        self.enter(.ready);
        self.notify(.info, "MCP server {s} connected", .{self.name});
    }

    fn reauthorize(self: *Connection) void {
        var oauth_diag: Diagnostics = .{};
        var probe_arena: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer probe_arena.deinit();
        const challenge = if (self.url) |u|
            oauth.probeChallenge(probe_arena.allocator(), &self.client, u) catch null
        else
            null;
        self.runInteractiveLogin(challenge, &oauth_diag) catch |err| switch (err) {
            error.Canceled => return,
            else => return self.fail(if (oauth_diag.len > 0) oauth_diag.message() else @errorName(err)),
        };
        // The old session may belong to the old credentials.
        self.clearSession();
        var diagnostics: Diagnostics = .{};
        var ignored: ?oauth.Challenge = null;
        const scratch = probe_arena.allocator();
        const opened = switch (self.protocol) {
            .session => self.initializeSession(scratch, null, &diagnostics, scratch, &ignored),
            .stateless => self.rpcInner(scratch, "server/discover", Empty{}, .{}, &diagnostics, scratch, &ignored),
        };
        _ = opened catch |err| switch (err) {
            error.Canceled => return,
            else => return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err)),
        };
        self.enter(.ready);
        self.notify(.info, "MCP server {s} reconnected", .{self.name});
    }

    fn runInteractiveLogin(
        self: *Connection,
        challenge: ?oauth.Challenge,
        diagnostics: *Diagnostics,
    ) oauth.Error!void {
        const url = self.url orelse return diagnostics.failWith(error.OAuth, "missing server URL", .{});
        const auth_guard = self.owner.auth_lock.lock(self.owner.io);
        defer auth_guard.unlock(self.owner.io);
        var flow = try oauth.startLogin(
            self.owner.gpa,
            self.owner.io,
            &self.client,
            url,
            challenge,
            self.oauth_cfg,
            diagnostics,
        );
        defer flow.deinit();
        var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const plain = try arena.print("MCP server {s} requires login: {s}", .{ self.name, flow.authorization_url });
        const md = try arena.print(
            "MCP server {s} requires login: [Sign in]({s})",
            .{ self.name, flow.authorization_url },
        );
        self.notifyBundle(.info, .{ .entries = &.{
            .{ .mime = tools.content.mime_markdown, .value = .{ .text = md } },
            .{ .mime = tools.content.mime_plain, .value = .{ .text = plain } },
        } });
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        const stored = try flow.waitAndExchange(
            scratch.allocator(),
            now_ms,
            self.owner.login_timeout,
            diagnostics,
        );
        const token = try StoredToken.init(self.owner.gpa, stored);
        {
            const guard = self.auth.lock(self.owner.io);
            defer guard.unlock(self.owner.io);
            if (guard.value.token) |*old| old.deinit();
            guard.value.token = token;
            guard.value.refresh_failed = false;
        }
        if (self.owner.auth_path) |path| if (self.resource_key) |key| {
            auth.saveEntry(
                self.owner.gpa,
                self.owner.io,
                path,
                key,
                .{ .kind = .{ .oauth = stored } },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => self.notify(.err, "MCP server {s}: could not save credentials to {s}", .{ self.name, path }),
            };
        };
    }

    fn initializeSession(
        self: *Connection,
        scratch: Allocator,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !std.json.Value {
        const started = try self.rpcInner(scratch, "initialize", .{
            .protocolVersion = session_version,
            .capabilities = Empty{},
            .clientInfo = client_info,
        }, .{ .abort = abort }, diagnostics, challenge_arena, challenge_out);
        try self.notifyServer(scratch, "notifications/initialized", diagnostics, challenge_arena, challenge_out);
        return started;
    }

    /// Determines the protocol of the server. Returns the result that holds
    /// its `instructions`.
    fn negotiate(
        self: *Connection,
        arena: Allocator,
        scratch: Allocator,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !std.json.Value {
        const stdio: ?*StdioClient = if (self.stdio) |*st| st else null;
        if (stdio == null) {
            self.protocol = .stateless;
            if (try self.discover(scratch, diagnostics, challenge_arena, challenge_out)) |found| return found;
            self.protocol = .{ .session = session_version };
            diagnostics.* = .{};
        }
        const started = try self.initializeSession(scratch, null, diagnostics, challenge_arena, challenge_out);
        if (started.object.get("protocolVersion")) |version| if (version == .string) {
            self.protocol = .{ .session = try arena.dupe(u8, version.string) };
        };
        return started;
    }

    /// The result of `server/discover`, or null when the server requires `initialize`.
    fn discover(
        self: *Connection,
        scratch: Allocator,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !?std.json.Value {
        const method = "server/discover";
        const reply = self.request(scratch, method, Empty{}, .{
            .timeout = self.owner.discover_timeout,
        }, diagnostics, challenge_arena, challenge_out) catch |err| switch (err) {
            error.Http => return null,
            else => return err,
        };
        const versions = if (reply.object.get("error")) |failure| versions: {
            switch (errorCode(failure) orelse return null) {
                .unsupported_protocol_version => {},
                .header_mismatch, .missing_client_capability => {
                    return try self.resultOf(reply, method, diagnostics);
                },
                _ => return null,
            }
            const data = failure.object.get("data") orelse break :versions null;
            break :versions if (data == .object) data.object.get("supported") else null;
        } else versions: {
            const result = reply.object.get("result") orelse return null;
            if (result != .object) return null;
            break :versions result.object.get("supportedVersions") orelse return null;
        };
        const support: Support = if (versions) |listed| .of(listed) else .none;
        return switch (support) {
            .stateless => try self.resultOf(reply, method, diagnostics),
            .session => null,
            .none => error.UnsupportedVersion,
        };
    }

    /// Which of jig's protocols a list of protocol versions allows.
    const Support = enum {
        stateless,
        session,
        none,

        fn of(versions: std.json.Value) Support {
            if (versions != .array) return .none;
            var found: Support = .none;
            for (versions.array.items) |version| {
                if (version != .string) continue;
                switch (std.mem.order(u8, version.string, stateless_version)) {
                    .eq => return .stateless,
                    .lt => found = .session,
                    .gt => {},
                }
            }
            return found;
        }
    };

    fn errorCode(failure: std.json.Value) ?RpcError {
        if (failure != .object) return null;
        const code = failure.object.get("code") orelse return null;
        return if (code == .integer) @fromBackingInt(code.integer) else null;
    }

    fn handshake(
        self: *Connection,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !void {
        const arena = self.arena_state.allocator();
        var scratch_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const started = self.negotiate(arena, scratch, diagnostics, challenge_arena, challenge_out) catch |err| {
            if (err != error.UnsupportedVersion) return err;
            return failHttp(diagnostics, "it supports none of jig's MCP protocol versions", .{});
        };
        if (self.description == null) {
            if (started.object.get("instructions")) |inst| if (inst == .string) {
                const trimmed = std.mem.trim(u8, inst.string, " \t\r\n");
                if (trimmed.len > 0) self.description = try arena.dupe(u8, trimmed);
            };
        }

        var found: std.ArrayList(Tool) = .empty;
        var remotes: std.ArrayList(Remote) = .empty;
        var cursor: ?[]const u8 = null;
        var pages: u32 = 0;
        while (pages < max_tool_pages) : (pages += 1) {
            const page = if (cursor) |next|
                try self.rpcInner(
                    scratch,
                    "tools/list",
                    .{ .cursor = next },
                    .{},
                    diagnostics,
                    challenge_arena,
                    challenge_out,
                )
            else
                try self.rpcInner(
                    scratch,
                    "tools/list",
                    Empty{},
                    .{},
                    diagnostics,
                    challenge_arena,
                    challenge_out,
                );
            const listed = page.object.get("tools") orelse
                return failHttp(diagnostics, "tools/list gave no tools", .{});
            if (listed != .array) return failHttp(diagnostics, "tools/list gave no list of tools", .{});
            for (listed.array.items) |item| {
                const tool = try self.toolOf(arena, item) orelse continue;
                try found.append(arena, tool.tool);
                try remotes.append(arena, tool.remote);
            }
            const next = page.object.get("nextCursor") orelse break;
            if (next != .string or next.string.len == 0) break;
            if (cursor) |prev| if (std.mem.eql(u8, prev, next.string)) break;
            cursor = try scratch.dupe(u8, next.string);
        }
        self.tools = found.items;
        self.remotes = remotes.items;
        self.by_name = .empty;
        try self.by_name.ensureTotalCapacity(arena, @intCast(self.tools.len));
        for (self.tools, self.remotes) |*tool, *remote| {
            tool.ctx = remote;
            const entry = self.by_name.getOrPutAssumeCapacity(tool.name);
            if (!entry.found_existing) entry.value_ptr.* = tool;
        }
    }

    /// The tool for an item of `tools/list`, or null when it is not kept or
    /// has no name.
    fn toolOf(self: *Connection, arena: Allocator, item: std.json.Value) !?struct { tool: Tool, remote: Remote } {
        if (item != .object) return null;
        const name = item.object.get("name") orelse return null;
        if (name != .string) return null;
        if (self.keep) |names| {
            for (names) |kept| {
                if (std.mem.eql(u8, kept, name.string)) break;
            } else return null;
        }
        const description = if (item.object.get("description")) |text|
            if (text == .string) text.string else ""
        else
            "";
        const schema: std.json.Value = item.object.get("inputSchema") orelse .{ .object = .empty };
        const header_params = switch (self.protocol) {
            .session => &.{},
            .stateless => HeaderParam.collect(arena, schema) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidAnnotation => {
                    self.notify(
                        .err,
                        "MCP server {s}: the tool {s} is not available because " ++
                            "its x-mcp-header annotations are not valid",
                        .{ self.name, name.string },
                    );
                    return null;
                },
            },
        };
        const parameters_json = try std.json.Stringify.valueAlloc(arena, schema, .{});
        return .{
            .tool = .{
                .name = try toolName(arena, self.name, name.string),
                .description = try arena.dupe(u8, description),
                .parameters_json = parameters_json,
                .result_json = if (item.object.get("outputSchema")) |output|
                    if (output == .object) try std.json.Stringify.valueAlloc(arena, output, .{}) else ""
                else
                    "",
                .annotations = try parseAnnotations(arena, item),
                .visibility = self.visibility,
                .background = !tools.schema.declaresBackgroundValue(schema),
                .namespace_description = self.description,
                .collapse = self.collapse,
                .icon = self.icon,
                .execute = call,
            },
            .remote = .{
                .connection = self,
                .name = try arena.dupe(u8, name.string),
                .header_params = header_params,
            },
        };
    }

    fn parseAnnotations(arena: Allocator, item: std.json.Value) Allocator.Error!tools.Annotations {
        const value = item.object.get("annotations") orelse return .{};
        if (value != .object) return .{};
        const title = if (value.object.get("title")) |v|
            if (v == .string) try arena.dupe(u8, v.string) else null
        else
            null;
        return .{
            .title = title,
            .read_only = boolValue(value, "readOnlyHint"),
            .destructive = boolValue(value, "destructiveHint"),
            .idempotent = boolValue(value, "idempotentHint"),
            .open_world = boolValue(value, "openWorldHint"),
        };
    }

    fn boolValue(object: std.json.Value, key: []const u8) ?bool {
        const value = object.object.get(key) orelse return null;
        return if (value == .bool) value.bool else null;
    }

    fn rpc(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        params: anytype,
        headers: []const std.http.Header,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
    ) !std.json.Value {
        if (self.stdio) |*st| try self.ensureStdioRunning(st, abort, diagnostics);
        var challenge: ?oauth.Challenge = null;
        const options: RequestOptions = .{ .abort = abort, .headers = headers, .mid_session = true };
        return self.rpcInner(arena, method, params, options, diagnostics, arena, &challenge);
    }

    fn ensureStdioRunning(self: *Connection, st: *StdioClient, abort: ?*Latch, diagnostics: *Diagnostics) !void {
        const io = self.owner.io;
        {
            const guard = st.state.lock(io);
            defer guard.unlock(io);
            if (guard.value.running) return;
            if (guard.value.closed) return failHttp(diagnostics, "stdio server closed", .{});
        }
        const restart_guard = st.restart_lock.lock(io);
        defer restart_guard.unlock(io);
        {
            const guard = st.state.lock(io);
            defer guard.unlock(io);
            if (guard.value.running) return;
            if (guard.value.closed) return failHttp(diagnostics, "stdio server closed", .{});
        }
        if (st.consecutive_failures >= max_restart_failures) {
            return failHttp(diagnostics, "stdio server repeatedly crashed; restart jig to retry", .{});
        }
        st.terminateCurrent();
        st.spawn(diagnostics) catch |err| {
            st.consecutive_failures += 1;
            return err;
        };
        var scratch_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        var ignored: ?oauth.Challenge = null;
        _ = self.initializeSession(scratch, abort, diagnostics, scratch, &ignored) catch |err| {
            st.consecutive_failures += 1;
            return err;
        };
        st.consecutive_failures = 0;
    }

    /// Sends a request and returns its result.
    fn rpcInner(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        params: anytype,
        options: RequestOptions,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !std.json.Value {
        const reply = try self.request(arena, method, params, options, diagnostics, challenge_arena, challenge_out);
        return self.resultOf(reply, method, diagnostics);
    }

    /// Sends a request and returns the response, which holds a result or an error.
    fn request(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        params: anytype,
        options: RequestOptions,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !std.json.Value {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const body = try encodeRequest(arena, id, method, params, self.protocol);
        const reply: ?std.json.Value = if (self.stdio) |*st|
            try st.request(arena, id, body, options.abort, diagnostics)
        else
            self.sendHttp(arena, .{
                .body = body,
                .id = id,
                .headers = switch (self.protocol) {
                    .session => &.{},
                    .stateless => try routingHeaders(arena, method, params, options.headers),
                },
                .timeout = options.timeout,
            }, options.abort, diagnostics, options.mid_session, challenge_arena, challenge_out) catch |err| {
                if (err == error.Aborted and self.protocol == .session) self.cancelRequest(arena, id);
                return err;
            };
        return reply orelse failHttp(diagnostics, "{s}: the server sent no response", .{method});
    }

    fn encodeRequest(
        arena: Allocator,
        id: u64,
        method: []const u8,
        params: anytype,
        protocol: Protocol,
    ) Allocator.Error![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        writeRequest(&out.writer, id, method, params, protocol) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeRequest(
        writer: *Io.Writer,
        id: u64,
        method: []const u8,
        params: anytype,
        protocol: Protocol,
    ) Io.Writer.Error!void {
        var json: std.json.Stringify = .{ .writer = writer };
        try json.beginObject();
        try json.objectField("jsonrpc");
        try json.write("2.0");
        try json.objectField("id");
        try json.write(id);
        try json.objectField("method");
        try json.write(method);
        try json.objectField("params");
        try json.beginObject();
        inline for (@typeInfo(@TypeOf(params)).@"struct".field_names) |name| {
            try json.objectField(name);
            try json.write(@field(params, name));
        }
        if (protocol == .stateless) {
            try json.objectField("_meta");
            try json.write(request_meta);
        }
        try json.endObject();
        try json.endObject();
    }

    /// The headers that repeat the method and the name in a request's body.
    fn routingHeaders(
        arena: Allocator,
        method: []const u8,
        params: anytype,
        extra: []const std.http.Header,
    ) Allocator.Error![]const std.http.Header {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{ .name = "mcp-method", .value = method });
        if (@hasField(@TypeOf(params), "name")) {
            try headers.append(arena, .{ .name = "mcp-name", .value = try headerValue(arena, params.name) });
        }
        try headers.appendSlice(arena, extra);
        return headers.items;
    }

    fn resultOf(
        self: *const Connection,
        reply: std.json.Value,
        method: []const u8,
        diagnostics: *Diagnostics,
    ) error{Http}!std.json.Value {
        if (reply.object.get("error")) |failure| {
            const text = if (failure == .object)
                if (failure.object.get("message")) |found|
                    if (found == .string) found.string else ""
                else
                    ""
            else
                "";
            return failHttp(
                diagnostics,
                "{s}: {s}",
                .{ method, if (text.len > 0) text else "the server gave an error" },
            );
        }
        const result = reply.object.get("result") orelse
            return failHttp(diagnostics, "{s}: the response has no result", .{method});
        if (result != .object) return failHttp(diagnostics, "{s}: the result is not an object", .{method});
        if (self.protocol == .session) return result;
        const kind = result.object.get("resultType") orelse return result;
        if (kind == .string) {
            if (std.mem.eql(u8, kind.string, "complete")) return result;
            if (std.mem.eql(u8, kind.string, "input_required")) {
                return failHttp(diagnostics, "{s}: the server requires input, which jig does not support", .{method});
            }
        }
        return failHttp(diagnostics, "{s}: the type of the result is unknown", .{method});
    }

    /// Sends `message`. When the server has lost the session, starts a new one
    /// and sends `message` once more.
    fn sendHttp(
        self: *Connection,
        arena: Allocator,
        message: Message,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
        mid_session: bool,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !?std.json.Value {
        return self.sendWithAuthRetry(
            arena,
            message,
            abort,
            diagnostics,
            mid_session,
            challenge_arena,
            challenge_out,
        ) catch |err| switch (err) {
            error.SessionExpired => {
                if (!mid_session) return error.Http;
                try self.renewSession(arena, abort, diagnostics);
                return self.sendWithAuthRetry(
                    arena,
                    message,
                    abort,
                    diagnostics,
                    mid_session,
                    challenge_arena,
                    challenge_out,
                ) catch |retry_err| switch (retry_err) {
                    error.SessionExpired => error.Http,
                    else => retry_err,
                };
            },
            else => err,
        };
    }

    /// Starts a new session unless a concurrent request already did.
    fn renewSession(
        self: *Connection,
        arena: Allocator,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
    ) error{ OutOfMemory, Http, Canceled, Aborted }!void {
        const guard = self.renew_lock.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        if (try self.currentSession(arena) != null) return;
        var ignored: ?oauth.Challenge = null;
        _ = self.initializeSession(arena, abort, diagnostics, arena, &ignored) catch |err| return switch (err) {
            error.OutOfMemory, error.Canceled, error.Aborted => |e| e,
            else => error.Http,
        };
    }

    fn sendWithAuthRetry(
        self: *Connection,
        arena: Allocator,
        message: Message,
        abort: ?*Latch,
        diagnostics: *Diagnostics,
        mid_session: bool,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !?std.json.Value {
        var never: Latch = .{};
        const stop = abort orelse if (message.timeout != null) &never else null;
        var attempt: u2 = 0;
        while (attempt < 2) : (attempt += 1) {
            const sent_token = try self.currentBearer(arena);
            const result = if (stop) |set|
                self.postAbortable(arena, message, set, sent_token, diagnostics, challenge_arena, challenge_out)
            else
                self.post(arena, message, sent_token, diagnostics, challenge_arena, challenge_out);
            return result catch |err| switch (err) {
                error.Unauthorized => {
                    if (attempt == 0 and !self.has_static_auth) {
                        switch (try self.refreshAfter401(sent_token)) {
                            .refreshed => continue,
                            .transient => return failHttp(diagnostics, "MCP token refresh failed transiently", .{}),
                            .canceled => return error.Canceled,
                            .reauth => {},
                        }
                    }
                    if (mid_session and !self.has_static_auth) {
                        self.triggerReauthorize();
                        return error.AuthRequired;
                    }
                    return error.Unauthorized;
                },
                else => return err,
            };
        }
        return error.Unauthorized;
    }

    fn triggerReauthorize(self: *Connection) void {
        const should_start = blk: {
            const guard = self.owner.lock.lock(self.owner.io);
            defer guard.unlock(self.owner.io);
            if (self.state == .authorizing) break :blk false;
            self.state = .authorizing;
            break :blk true;
        };
        if (!should_start) return;
        self.owner.connecting.concurrent(self.owner.io, Connection.reauthorize, .{self}) catch {
            self.fail("cannot start re-authentication task");
        };
    }

    fn notifyServer(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !void {
        const body = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .method = method }, .{});
        if (self.stdio) |*st| {
            st.writeLine(body) catch return failHttp(diagnostics, "stdio server disconnected", .{});
            return;
        }
        const message: Message = .{ .body = body };
        _ = try self.sendWithAuthRetry(arena, message, null, diagnostics, false, challenge_arena, challenge_out);
    }

    fn cancelRequest(self: *Connection, arena: Allocator, id: u64) void {
        const body = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .method = "notifications/cancelled",
            .params = .{ .requestId = id, .reason = "the user interrupted" },
        }, .{}) catch return;
        var diagnostics: Diagnostics = .{};
        var never: Latch = .{};
        var ignored: ?oauth.Challenge = null;
        const tok = self.cachedBearer(arena) catch null;
        _ = self.postAbortable(
            arena,
            .{ .body = body, .timeout = cancel_wait },
            &never,
            tok,
            &diagnostics,
            arena,
            &ignored,
        ) catch {}; // ziglint-ignore: Z026
    }

    fn postAbortable(
        self: *Connection,
        arena: Allocator,
        message: Message,
        abort: *Latch,
        bearer: ?[]const u8,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !?std.json.Value {
        // A blocked socket read does not see the abort, so the request runs
        // in its own task and the abort cancels it.
        const Done = union(enum) {
            reply: PostError!?std.json.Value,
            stop: bool,
            late: Io.Cancelable!void,
        };
        var buffer: [3]Done = undefined;
        var select: Io.Select(Done) = .init(self.owner.io, &buffer);
        defer select.cancelDiscard();
        try select.concurrent(.stop, Latch.wait, .{ abort, self.owner.io, .none });
        if (message.timeout) |limit| try select.concurrent(.late, Io.sleep, .{ self.owner.io, limit, .awake });
        try select.concurrent(
            .reply,
            post,
            .{ self, arena, message, bearer, diagnostics, challenge_arena, challenge_out },
        );
        while (true) switch (try select.await()) {
            .reply => |result| return result,
            .stop => |set| if (set) return error.Aborted,
            .late => |result| {
                // Join `post` before touching `diagnostics` so it cannot race on the buffer.
                select.cancelDiscard();
                result catch return error.Canceled;
                return failHttp(diagnostics, "the server did not answer in time", .{});
            },
        };
    }

    const PostError = error{ OutOfMemory, Http, Unauthorized, MissingScope, SessionExpired, Canceled };

    const RefreshOutcome = enum { refreshed, reauth, transient, canceled };

    fn cachedBearer(self: *Connection, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.has_static_auth) return null;
        const guard = self.auth.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        const active = guard.value.token orelse return null;
        return try arena.print("Bearer {s}", .{active.stored.access});
    }

    fn currentBearer(self: *Connection, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.has_static_auth) return null;
        const guard = self.auth.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        const state = guard.value;
        const tok = state.token orelse return null;
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        if (tok.stored.expires) |exp| {
            if (exp -| refresh_skew_ms <= now_ms) {
                if (!try self.adoptDiskTokenLocked(state, now_ms, true) and
                    !state.refresh_failed and
                    tok.stored.refresh != null)
                {
                    if (self.refreshLocked(state)) |_| {} else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.OAuth => state.refresh_failed = true,
                        error.Transient, error.Timeout, error.Canceled => {},
                    }
                }
            }
        }
        const active = state.token orelse return null;
        return try arena.print("Bearer {s}", .{active.stored.access});
    }

    fn refreshAfter401(self: *Connection, sent_bearer: ?[]const u8) Allocator.Error!RefreshOutcome {
        const guard = self.auth.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        const state = guard.value;
        const tok = state.token orelse return .reauth;
        if (sent_bearer) |sent| {
            if (std.mem.startsWith(u8, sent, "Bearer ") and
                !std.mem.eql(u8, sent["Bearer ".len..], tok.stored.access))
            {
                return .refreshed;
            }
        }
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        if (try self.adoptDiskTokenLocked(state, now_ms, true)) {
            return .refreshed;
        }

        if (state.refresh_failed or tok.stored.refresh == null) {
            return .reauth;
        }

        return if (self.refreshLocked(state)) |ok|
            if (ok) .refreshed else .reauth
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OAuth => {
                state.refresh_failed = true;
                return .reauth;
            },
            error.Transient, error.Timeout => .transient,
            error.Canceled => .canceled,
        };
    }

    fn adoptDiskTokenLocked(
        self: *Connection,
        state: *TokenState,
        now_ms: i64,
        require_fresh: bool,
    ) Allocator.Error!bool {
        const tok = state.token orelse return false;
        const path = self.owner.auth_path orelse return false;
        const key = self.resource_key orelse return false;
        var disk_arena: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer disk_arena.deinit();
        const store = auth.load(disk_arena.allocator(), self.owner.io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadFile, error.Unreadable => return false,
        };
        const stored = if (store.map.get(key)) |stored| switch (stored.kind) {
            .oauth => |o| o,
            else => return false,
        } else return false;

        if (require_fresh) {
            const fresh = if (stored.expires) |exp| exp -| refresh_skew_ms > now_ms else true;
            if (!fresh or std.mem.eql(u8, stored.access, tok.stored.access)) {
                return false;
            }
        } else {
            const disk_refresh = stored.refresh orelse return false;
            if (tok.stored.refresh) |cur| {
                if (std.mem.eql(u8, disk_refresh, cur)) {
                    return false;
                }
            }
        }

        const adopted = try StoredToken.init(self.owner.gpa, stored);
        if (state.token) |*old| old.deinit();
        state.token = adopted;
        state.refresh_failed = false;
        return true;
    }

    fn refreshLocked(self: *Connection, state: *TokenState) oauth.Error!bool {
        var diag: Diagnostics = .{};
        var save_failed = false;
        const outcome: oauth.Error!bool = locked: {
            var guard: ?auth.FileLock = null;
            if (self.owner.auth_path) |path| if (self.resource_key != null) {
                guard = auth.FileLock.acquire(self.owner.gpa, self.owner.io, path) catch |err| blk: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Canceled) return error.Canceled;
                    break :blk null;
                };
            };
            defer if (guard) |*g| g.release(self.owner.io);

            const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
            if (try self.adoptDiskTokenLocked(state, now_ms, true)) break :locked true;
            _ = try self.adoptDiskTokenLocked(state, now_ms, false);

            const tok = state.token orelse break :locked false;
            var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
            defer scratch.deinit();
            const updated = self.refreshWithTimeout(scratch.allocator(), tok.stored, now_ms, &diag) catch |err| {
                break :locked err;
            };
            const token = try StoredToken.init(self.owner.gpa, updated);
            if (state.token) |*old| old.deinit();
            state.token = token;
            state.refresh_failed = false;
            if (self.owner.auth_path) |path| {
                if (self.resource_key) |key| {
                    const saved = if (guard != null)
                        auth.saveEntryLocked(
                            self.owner.gpa,
                            self.owner.io,
                            path,
                            key,
                            .{ .kind = .{ .oauth = updated } },
                        )
                    else
                        auth.saveEntry(
                            self.owner.gpa,
                            self.owner.io,
                            path,
                            key,
                            .{ .kind = .{ .oauth = updated } },
                        );

                    if (saved) |_| {} else |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        save_failed = true;
                    }
                }
            }

            break :locked true;
        };
        if (save_failed) {
            self.notify(.err, "MCP server {s}: could not save refreshed credentials", .{self.name});
        }
        return outcome catch |err| {
            if (err != error.OutOfMemory and err != error.Canceled) {
                const reason = if (diag.len > 0) diag.message() else @errorName(err);
                self.notify(.err, "MCP server {s}: token refresh failed ({s})", .{ self.name, reason });
            }
            return err;
        };
    }

    fn refreshWithTimeout(
        self: *Connection,
        arena: Allocator,
        stored: oauth.Grant,
        now_ms: i64,
        diag: *Diagnostics,
    ) oauth.Error!oauth.Grant {
        const Done = union(enum) {
            refreshed: oauth.Error!oauth.Grant,
            late: Io.Cancelable!void,
        };
        var buf: [2]Done = undefined;
        var select: Io.Select(Done) = .init(self.owner.io, &buf);
        defer select.cancelDiscard();
        select.concurrent(
            .refreshed,
            oauth.refresh,
            .{ arena, &self.client, stored, now_ms, diag },
        ) catch {
            return oauth.refresh(arena, &self.client, stored, now_ms, diag);
        };
        // If scheduling the timeout fails, still wait on the in-flight refresh
        // rather than starting a second concurrent call on the same arena.
        select.concurrent(
            .late,
            Io.sleep,
            .{ self.owner.io, refresh_timeout, .awake },
        ) catch {}; // ziglint-ignore: Z026
        return switch (try select.await()) {
            .refreshed => |res| res,
            .late => |res| {
                select.cancelDiscard();
                res catch return error.Canceled;
                return error.Timeout;
            },
        };
    }

    fn currentSession(self: *Connection, arena: Allocator) Allocator.Error!?[]const u8 {
        const guard = self.session.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        const session = guard.value.* orelse return null;
        return try arena.dupe(u8, session);
    }

    fn clearSession(self: *Connection) void {
        const guard = self.session.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        if (guard.value.*) |existing| self.owner.gpa.free(existing);
        guard.value.* = null;
    }

    fn dropSession(self: *Connection, sent: []const u8) void {
        const guard = self.session.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        const existing = guard.value.* orelse return;
        if (!std.mem.eql(u8, existing, sent)) return;
        self.owner.gpa.free(existing);
        guard.value.* = null;
    }

    fn updateSession(self: *Connection, value: []const u8) Allocator.Error!void {
        const guard = self.session.lock(self.owner.io);
        defer guard.unlock(self.owner.io);
        if (guard.value.*) |existing| if (std.mem.eql(u8, existing, value)) return;
        const duped = try self.owner.gpa.dupe(u8, value);
        if (guard.value.*) |existing| self.owner.gpa.free(existing);
        guard.value.* = duped;
    }

    fn post(
        self: *Connection,
        arena: Allocator,
        message: Message,
        bearer: ?[]const u8,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) PostError!?std.json.Value {
        var exchange: Exchange = undefined;
        try exchange.open(self, arena, message, bearer, diagnostics, challenge_arena, challenge_out);
        defer exchange.close();
        const wanted = message.id orelse {
            exchange.discard();
            return null;
        };
        if (exchange.body == .refusal) return exchange.body.refusal;
        while (try exchange.next(arena, diagnostics)) |received| {
            if (isResponseTo(received, wanted)) return received;
        }
        return null;
    }

    /// A POST whose response is open. Its messages can be read one at a time.
    /// Must not move after `open`.
    const Exchange = struct {
        gpa: Allocator,
        request: http_client.Request,
        response: http_client.Response,
        transfer: [16 * 1024]u8,
        reader: *Io.Reader,
        body: Body,

        const Body = union(enum) {
            /// One JSON message that has not been read.
            single,
            stream: sse.Events,
            /// The JSON-RPC error of a response whose status is not a success.
            refusal: std.json.Value,
            ended,
        };

        /// Sends `message` and reads the response head. Fails unless the status is
        /// a success or the body holds a JSON-RPC error of `stateless_version`.
        fn open(
            self: *Exchange,
            connection: *Connection,
            arena: Allocator,
            message: Message,
            bearer: ?[]const u8,
            diagnostics: *Diagnostics,
            challenge_arena: Allocator,
            challenge_out: *?oauth.Challenge,
        ) PostError!void {
            const sent_session = try connection.currentSession(arena);
            const headers = try connection.requestHeaders(arena, sent_session, bearer, message.headers);
            self.gpa = connection.owner.gpa;
            self.request = connection.client.request(.POST, connection.uri.?, .{
                .content_type = "application/json",
                .extra_headers = headers,
            }) catch |err| return httpFail(null, diagnostics, err);
            errdefer self.request.deinit();
            self.request.sendBodyComplete(message.body) catch |err| {
                return httpFail(self.request.connection, diagnostics, err);
            };
            self.response = self.request.receiveHead() catch |err| {
                return httpFail(self.request.connection, diagnostics, err);
            };

            var challenge: ?oauth.Challenge = null;
            var it = self.response.head.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                    if (connection.protocol == .session) try connection.updateSession(header.value);
                } else if (std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) {
                    if (challenge == null) challenge = try oauth.parseChallenge(challenge_arena, header.value);
                }
            }
            const streams = if (self.response.head.content_type) |kind|
                std.ascii.startsWithIgnoreCase(kind, "text/event-stream")
            else
                false;
            self.body = if (streams) .{ .stream = .{} } else .single;
            const status = self.response.head.status;
            self.reader = self.response.reader(&self.transfer);
            if (status.class() == .success) return;
            if (status == .unauthorized) challenge_out.* = challenge;
            return self.refuse(connection, arena, message, status, sent_session, challenge, diagnostics);
        }

        fn close(self: *Exchange) void {
            switch (self.body) {
                .stream => |*events| events.deinit(self.gpa),
                .single, .refusal, .ended => {},
            }
            self.request.deinit();
            self.* = undefined;
        }

        /// Handles a response whose status is not a success.
        fn refuse(
            self: *Exchange,
            connection: *Connection,
            arena: Allocator,
            message: Message,
            status: http_client.Status,
            sent_session: ?[]const u8,
            challenge: ?oauth.Challenge,
            diagnostics: *Diagnostics,
        ) PostError!void {
            if (status == .unauthorized) {
                self.discard();
                diagnostics.print("HTTP 401: authentication required", .{});
                return error.Unauthorized;
            }
            if (status == .forbidden) if (challenge) |ch| if (ch.err) |code| {
                if (std.mem.eql(u8, code, "insufficient_scope")) {
                    self.discard();
                    connection.notifyMissingScopes(ch.scope);
                    diagnostics.print("HTTP 403: insufficient_scope", .{});
                    return error.MissingScope;
                }
            };
            const text = self.reader.allocRemaining(arena, .limited(16 * 1024)) catch "";
            if (connection.protocol == .stateless and message.id != null) {
                if (try parseMessage(arena, text)) |reply| if (reply.object.get("error")) |failure| {
                    if (errorCode(failure) != null) {
                        self.body = .{ .refusal = reply };
                        return;
                    }
                };
            }
            diagnostics.print("HTTP {d}: {s}", .{
                @backingInt(status),
                std.mem.trim(u8, text, &std.ascii.whitespace),
            });
            if (status == .not_found) if (sent_session) |sent| {
                connection.dropSession(sent);
                return error.SessionExpired;
            };
            return error.Http;
        }

        fn discard(self: *Exchange) void {
            if (self.reader == Io.Reader.ending) return;
            // ziglint-ignore: Z026
            _ = self.reader.discardRemaining() catch {};
        }

        /// The next JSON message. Skips data that is not JSON. Null at the end
        /// of the response.
        fn next(self: *Exchange, arena: Allocator, diagnostics: *Diagnostics) PostError!?std.json.Value {
            switch (self.body) {
                .refusal, .ended => return null,
                .single => {
                    self.body = .ended;
                    const text = self.reader.allocRemaining(arena, .limited(64 * 1024 * 1024)) catch |err| {
                        return httpFail(self.request.connection, diagnostics, err);
                    };
                    return parseMessage(arena, text);
                },
                .stream => |*events| {
                    while (events.next(self.gpa, self.reader) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return httpFail(self.request.connection, diagnostics, err),
                    }) |data| {
                        if (try parseMessage(arena, data)) |message| return message;
                    }
                    return null;
                },
            }
        }
    };

    fn requestHeaders(
        self: *Connection,
        arena: Allocator,
        session: ?[]const u8,
        bearer: ?[]const u8,
        extra: []const std.http.Header,
    ) Allocator.Error![]const std.http.Header {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{ .name = "accept", .value = "application/json, text/event-stream" });
        try headers.append(arena, .{ .name = "mcp-protocol-version", .value = self.protocol.version() });
        if (session) |value| try headers.append(arena, .{ .name = "mcp-session-id", .value = value });
        if (bearer) |value| try headers.append(arena, .{ .name = "authorization", .value = value });
        try headers.appendSlice(arena, extra);
        try headers.appendSlice(arena, self.headers);
        return headers.items;
    }

    fn notifyMissingScopes(self: *Connection, scopes: ?[]const u8) void {
        if (scopes) |names| {
            self.notify(
                .err,
                "MCP server {s} requires additional scopes ({s}); run `jig auth login mcp:{s}`",
                .{ self.name, names, self.name },
            );
        } else {
            self.notify(
                .err,
                "MCP server {s} requires additional scopes; run `jig auth login mcp:{s}`",
                .{ self.name, self.name },
            );
        }
    }

    fn httpFail(
        connection: ?*http_client.Connection,
        diagnostics: *Diagnostics,
        err: anyerror,
    ) error{ Http, Canceled } {
        const cause = http_client.Connection.unwrapError(connection, err);
        if (cause == error.Canceled) return error.Canceled;
        return failHttp(diagnostics, "{s}", .{@errorName(cause)});
    }

    /// The JSON object in `text`, or null when it holds none.
    fn parseMessage(arena: Allocator, text: []const u8) error{OutOfMemory}!?std.json.Value {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return if (value == .object) value else null;
    }

    fn isResponseTo(message: std.json.Value, id: u64) bool {
        const given = message.object.get("id") orelse return false;
        return switch (given) {
            .integer => |number| number == id,
            .string => |string| std.fmt.parseInt(u64, string, 10) catch null == id,
            else => false,
        };
    }
};

/// The tool of a server that a jig tool stands for.
const Remote = struct {
    connection: *Connection,
    name: []const u8,
    header_params: []const HeaderParam,
};

/// A tool parameter that a call repeats in an HTTP header.
const HeaderParam = struct {
    header: []const u8,
    /// The property names from the arguments to the parameter.
    path: []const []const u8,

    const annotation = "x-mcp-header";
    const max_depth = 32;
    const Error = error{ OutOfMemory, InvalidAnnotation };

    /// The parameters that `schema` marks with `x-mcp-header`.
    fn collect(arena: Allocator, schema: std.json.Value) Error![]const HeaderParam {
        var found: std.ArrayList(HeaderParam) = .empty;
        try visit(arena, schema, &.{}, &found);
        return found.items;
    }

    fn visit(
        arena: Allocator,
        schema: std.json.Value,
        path: []const []const u8,
        found: *std.ArrayList(HeaderParam),
    ) Error!void {
        if (schema != .object) return;
        if (path.len > max_depth) return error.InvalidAnnotation;
        for (schema.object.keys(), schema.object.values()) |key, value| {
            if (std.mem.eql(u8, key, annotation)) {
                if (path.len == 0 or !isPrimitive(schema)) return error.InvalidAnnotation;
                try add(arena, value, path, found);
            } else if (std.mem.eql(u8, key, "properties") and value == .object) {
                for (value.object.keys(), value.object.values()) |name, property| {
                    const inner = try std.mem.concat(arena, []const u8, &.{ path, &.{try arena.dupe(u8, name)} });
                    try visit(arena, property, inner, found);
                }
            } else if (isAnnotated(value, max_depth)) return error.InvalidAnnotation;
        }
    }

    fn add(
        arena: Allocator,
        name: std.json.Value,
        path: []const []const u8,
        found: *std.ArrayList(HeaderParam),
    ) Error!void {
        if (name != .string or !http_client.isToken(name.string)) return error.InvalidAnnotation;
        const header = try arena.print("Mcp-Param-{s}", .{name.string});
        for (found.items) |other| {
            if (std.ascii.eqlIgnoreCase(other.header, header)) return error.InvalidAnnotation;
        }
        try found.append(arena, .{ .header = header, .path = path });
    }

    fn isPrimitive(schema: std.json.Value) bool {
        const kind = schema.object.get("type") orelse return false;
        if (kind != .string) return false;
        for ([_][]const u8{ "string", "integer", "boolean" }) |name| {
            if (std.mem.eql(u8, kind.string, name)) return true;
        }
        return false;
    }

    /// Whether `value` contains the annotation or is nested too deeply to check.
    fn isAnnotated(value: std.json.Value, depth: u32) bool {
        if (depth == 0) return true;
        switch (value) {
            .object => |object| for (object.keys(), object.values()) |key, inner| {
                if (std.mem.eql(u8, key, annotation) or isAnnotated(inner, depth - 1)) return true;
            },
            .array => |array| for (array.items) |inner| if (isAnnotated(inner, depth - 1)) return true,
            else => {},
        }
        return false;
    }

    /// The headers for the parameters that have a value in `arguments`.
    fn headers(
        arena: Allocator,
        params: []const HeaderParam,
        arguments: std.json.Value,
    ) Allocator.Error![]const std.http.Header {
        var out: std.ArrayList(std.http.Header) = .empty;
        for (params) |param| {
            const value = param.find(arguments) orelse continue;
            const text = switch (value) {
                .string => |string| try headerValue(arena, string),
                .integer => |number| try arena.print("{d}", .{number}),
                .float => |number| try arena.print("{d}", .{number}),
                .bool => |flag| if (flag) "true" else "false",
                else => continue,
            };
            try out.append(arena, .{ .name = param.header, .value = text });
        }
        return out.items;
    }

    fn find(self: HeaderParam, arguments: std.json.Value) ?std.json.Value {
        var value = arguments;
        for (self.path) |name| {
            if (value != .object) return null;
            value = value.object.get(name) orelse return null;
        }
        return value;
    }
};

/// `text` as the value of an `Mcp-Name` or `Mcp-Param` header. Text that a
/// header cannot hold unchanged is encoded as Base64.
fn headerValue(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const prefix = "=?base64?";
    const suffix = "?=";
    const plain = for (text) |byte| {
        if (byte != '\t' and !std.ascii.isPrint(byte)) break false;
    } else true;
    const padded = std.mem.trim(u8, text, " \t").len != text.len;
    const marked = std.mem.startsWith(u8, text, prefix) and std.mem.endsWith(u8, text, suffix);
    if (plain and !padded and !marked) return text;
    const encoder = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, prefix.len + encoder.calcSize(text.len) + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    _ = encoder.encode(out[prefix.len .. out.len - suffix.len], text);
    @memcpy(out[out.len - suffix.len ..], suffix);
    return out;
}

pub fn namespace(arena: Allocator, server: []const u8) Allocator.Error![]const u8 {
    const name = try arena.dupe(u8, server);
    sanitize(name);
    return name;
}

fn sanitize(name: []u8) void {
    for (name) |*byte| {
        if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '-') byte.* = '_';
    }
}

pub fn toolName(arena: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]const u8 {
    const name = try arena.print("{s}__{s}", .{ server, tool });
    sanitize(name);
    return name[0..@min(name.len, 64)];
}

fn call(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const remote: *const Remote = @ptrCast(@alignCast(tool.ctx.?));
    const raw = if (args_json.len == 0) "{}" else args_json;
    const arguments = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch
        return tools.fail(arena, "the arguments are not JSON", .{});
    var diagnostics: Diagnostics = .{};
    const headers = HeaderParam.headers(arena, remote.header_params, arguments) catch
        return tools.fail(arena, "out of memory", .{});
    const result = remote.connection.rpc(
        arena,
        "tools/call",
        .{ .name = remote.name, .arguments = arguments },
        headers,
        ctx.call.abort,
        &diagnostics,
    ) catch |err| switch (err) {
        error.Aborted => return tools.plainResult(arena, "aborted by user", true),
        error.OutOfMemory => return tools.fail(arena, "out of memory", .{}),
        error.AuthRequired => return tools.fail(
            arena,
            "MCP server {s} disconnected (authentication required). " ++
                "A login URL has been shown to the user; retry after they log in.",
            .{remote.connection.name},
        ),
        else => return tools.fail(
            arena,
            "{s}",
            .{if (diagnostics.len > 0) diagnostics.message() else @errorName(err)},
        ),
    };
    const failed = if (result.object.get("isError")) |flag| flag == .bool and flag.bool else false;
    const text = resultText(arena, result) catch return tools.fail(arena, "out of memory", .{});
    var output = tools.plainResult(arena, text, failed);
    if (result.object.get("structuredContent")) |structured| if (structured != .null) {
        output.details_json = std.json.Stringify.valueAlloc(arena, structured, .{}) catch "";
    };
    return output;
}

/// The text of a `tools/call` result for a model.
fn resultText(arena: Allocator, result: std.json.Value) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    if (result.object.get("content")) |items| if (items == .array) for (items.array.items) |item| {
        if (item != .object) continue;
        const kind = if (item.object.get("type")) |found| if (found == .string) found.string else "" else "";
        if (out.written().len > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
        if (std.mem.eql(u8, kind, "text")) {
            const text = item.object.get("text") orelse continue;
            if (text == .string) out.writer.writeAll(text.string) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, kind, "resource_link")) {
            const uri = item.object.get("uri") orelse continue;
            if (uri == .string) out.writer.print("[resource {s}]", .{uri.string}) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, kind, "resource")) {
            const resource = item.object.get("resource") orelse continue;
            if (resource != .object) continue;
            if (resource.object.get("text")) |text| if (text == .string) {
                out.writer.writeAll(text.string) catch return error.OutOfMemory;
                continue;
            };
            if (resource.object.get("uri")) |uri| if (uri == .string) {
                out.writer.print("[resource {s}]", .{uri.string}) catch return error.OutOfMemory;
            };
        } else {
            out.writer.print("[{s} left out]", .{kind}) catch return error.OutOfMemory;
        }
    };
    if (out.written().len == 0) if (result.object.get("structuredContent")) |structured| if (structured != .null) {
        std.json.Stringify.value(structured, .{}, &out.writer) catch return error.OutOfMemory;
    };
    return out.written();
}

const testing = std.testing;

/// Local HTTP MCP server handling `initialize`, SSE `tools/list` and
/// `tools/call` while recording received requests.
const FakeServer = struct {
    io: Io,
    server: Io.net.Server,
    task: Io.Future(void),
    clients: Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    lock: Locked(void) = .init({}),
    /// One line for each request: its method, its session and its `x-team` header.
    seen: std.ArrayList(u8) = .empty,
    url_buffer: [64]u8 = undefined,
    url_len: usize = 0,
    repeat_cursor: bool = false,
    rotate_session: bool = false,
    live_session: u32 = 1,
    /// Guarded by `lock`. Answer 404 to a request with any other session.
    check_session: bool = false,
    /// Guarded by `lock`. Answer 404 to every `tools/call`.
    lose_calls: bool = false,
    session_seq: std.atomic.Value(u32) = .init(1),
    required_token: ?[]const u8 = null,
    reject_refresh: bool = false,
    refresh_count: std.atomic.Value(u32) = .init(0),
    refresh_delay_ms: u32 = 0,
    instructions: ?[]const u8 = null,
    versions: Versions = .{ .session = .unknown_method },
    /// Whether the tools of a stateless server have `x-mcp-header` annotations.
    annotated: bool = false,
    base_buf: [64]u8 = undefined,
    base_len: usize = 0,

    const Versions = union(enum) {
        /// Only versions that start with `initialize`. Holds the reply to `server/discover`.
        session: enum { unknown_method, bad_request, not_found, broken, silent },
        /// Only 2026-07-28.
        stateless,
        /// Rejects 2026-07-28 and lists these versions, a JSON array.
        other: []const u8,
    };

    fn baseUrl(self: *const FakeServer) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    fn start(self: *FakeServer, io: Io) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .server = address.listen(io, .{}) catch |err| switch (err) {
                error.Unexpected => return error.SkipZigTest,
                else => |e| return e,
            },
            .task = undefined,
        };
        const port = self.server.socket.address.getPort();
        self.base_len = (std.mem.print(&self.base_buf, "http://127.0.0.1:{d}", .{port}) catch unreachable).len;
        self.url_len = (std.mem.print(&self.url_buffer, "http://127.0.0.1:{d}/mcp", .{port}) catch unreachable).len;
        self.task = try self.io.concurrent(serve, .{self});
    }

    fn deinit(self: *FakeServer) void {
        self.stopped.store(true, .release);
        self.task.cancel(self.io);
        self.clients.cancel(self.io);
        self.server.deinit(self.io);
        self.seen.deinit(testing.allocator);
        self.* = undefined;
    }

    fn url(self: *const FakeServer) []const u8 {
        return self.url_buffer[0..self.url_len];
    }

    fn serve(self: *FakeServer) void {
        while (!self.stopped.load(.acquire)) {
            const connection = self.server.accept(self.io) catch return;
            self.clients.concurrent(self.io, handleClient, .{ self, connection }) catch {
                connection.close(self.io);
            };
        }
    }

    fn handleClient(self: *FakeServer, connection: Io.net.Stream) void {
        defer connection.close(self.io);
        // ziglint-ignore: Z026
        self.answer(connection) catch {};
    }

    fn answer(self: *FakeServer, connection: Io.net.Stream) !void {
        var read_buffer: [8192]u8 = undefined;
        var write_buffer: [8192]u8 = undefined;
        var reader = connection.reader(self.io, &read_buffer);
        var writer = connection.writer(self.io, &write_buffer);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (!self.stopped.load(.acquire)) {
            var request = http.receiveHead() catch return;
            var session: []const u8 = "-";
            var team: []const u8 = "-";
            var auth_hdr: []const u8 = "";
            var session_buffer: [64]u8 = undefined;
            var team_buffer: [64]u8 = undefined;
            var auth_buffer: [128]u8 = undefined;
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var headers: std.ArrayList(std.http.Header) = .empty;
            var it = request.iterateHeaders();
            while (it.next()) |header| {
                try headers.append(arena, .{
                    .name = try arena.dupe(u8, header.name),
                    .value = try arena.dupe(u8, header.value),
                });
                if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                    session = try copyInto(&session_buffer, header.value);
                }
                if (std.ascii.eqlIgnoreCase(header.name, "x-team")) {
                    team = try copyInto(&team_buffer, header.value);
                }
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    auth_hdr = try copyInto(&auth_buffer, header.value);
                }
            }
            const target = request.head.target;
            if (!std.mem.eql(u8, target, "/mcp")) {
                try self.answerOAuth(arena, &request, target);
                continue;
            }
            const wanted_tok = blk: {
                const guard = self.lock.lock(self.io);
                defer guard.unlock(self.io);
                break :blk self.required_token;
            };
            if (wanted_tok) |tok| {
                const expected = try arena.print("Bearer {s}", .{tok});
                if (!std.mem.eql(u8, auth_hdr, expected)) {
                    var body_buf: [1024]u8 = undefined;
                    const body = request.readerExpectNone(&body_buf);
                    // A request with no body gets the shared `Reader.ending`, which is read-only.
                    // ziglint-ignore: Z026
                    if (body != Io.Reader.ending) _ = body.discardRemaining() catch {};
                    const www = try arena.print(
                        "Bearer realm=\"OAuth\", resource_metadata=\"{s}/.well-known/custom-prm/mcp\"",
                        .{self.baseUrl()},
                    );
                    try request.respond("unauthorized", .{
                        .status = .unauthorized,
                        .extra_headers = &.{.{ .name = "www-authenticate", .value = www }},
                    });
                    continue;
                }
            }
            var body_buffer: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buffer);
            const body = try body_reader.allocRemaining(arena, .limited(1 << 20));
            const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const given = try std.json.parseFromValueLeaky(Given, arena, message, .{ .ignore_unknown_fields = true });
            const method = message.object.get("method").?.string;
            {
                const guard = self.lock.lock(self.io);
                defer guard.unlock(self.io);
                try self.seen.print(testing.allocator, "{s} {s} {s}\n", .{ method, session, team });
            }
            if (self.versions == .stateless) {
                try self.answerStateless(arena, &request, headers.items, given);
                continue;
            }
            if (std.mem.eql(u8, method, "server/discover")) {
                if (try self.refuseDiscover(arena, &request, given)) continue;
            }
            const live = blk: {
                const guard = self.lock.lock(self.io);
                defer guard.unlock(self.io);
                const live = try arena.print("s-{d}", .{self.live_session});
                const stale = self.check_session and !std.mem.eql(u8, session, "-") and
                    !std.mem.eql(u8, session, live);
                const lost = self.lose_calls and std.mem.eql(u8, method, "tools/call");
                break :blk if (stale or lost) null else live;
            };
            if (live == null) {
                try request.respond("Session not found", .{ .status = .not_found });
                continue;
            }
            const id = if (message.object.get("id")) |found| found.integer else {
                try request.respond("", .{ .status = .accepted });
                continue;
            };
            if (std.mem.eql(u8, method, "initialize")) {
                const inst_field = if (self.instructions) |inst|
                    try arena.print(",\"instructions\":{f}", .{std.json.fmt(inst, .{})})
                else
                    "";
                const init_body = try arena.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":\"2025-06-18\"," ++
                        "\"capabilities\":{{\"tools\":{{}}}}," ++
                        "\"serverInfo\":{{\"name\":\"fake\",\"version\":\"1\"}}{s}}}}}",
                    .{ id, inst_field },
                );
                try request.respond(init_body, .{ .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "mcp-session-id", .value = live.? },
                } });
            } else if (std.mem.eql(u8, method, "tools/list")) {
                const page = if (self.repeat_cursor)
                    "{\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}],\"nextCursor\":\"loop\"}"
                else if (message.object.get("params").?.object.get("cursor") == null)
                    "{\"tools\":[{\"name\":\"search\",\"description\":\"Finds things.\"," ++
                        "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}," ++
                        "\"outputSchema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}," ++
                        "\"annotations\":{\"title\":\"Search\",\"readOnlyHint\":true,\"destructiveHint\":false," ++
                        "\"idempotentHint\":true,\"openWorldHint\":false}}]," ++
                        "\"nextCursor\":\"2\"}"
                else
                    "{\"tools\":[{\"name\":\"drop.all\"," ++
                        "\"inputSchema\":{\"type\":\"object\"," ++
                        "\"properties\":{\"background\":{\"type\":\"boolean\"}}}," ++
                        "\"outputSchema\":null," ++
                        "\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":true," ++
                        "\"idempotentHint\":\"bad\"}}," ++
                        "{\"name\":\"hidden\",\"inputSchema\":{\"type\":\"object\"}}]}";
                const sse_body = try arena.print(
                    "event: message\n" ++
                        "data: {{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{{}}}}\n\n" ++
                        "data: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n\n",
                    .{ id, page },
                );
                try request.respond(sse_body, .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                });
            } else if (std.mem.eql(u8, method, "tools/call")) {
                const params = message.object.get("params").?.object;
                const q = params.get("arguments").?.object.get("q").?.string;
                if (std.mem.eql(u8, q, "wait")) {
                    try Io.sleep(self.io, .fromSeconds(10), .awake);
                }
                const next_session = if (self.rotate_session)
                    try arena.print("s-{d}", .{self.session_seq.fetchAdd(1, .monotonic)})
                else
                    null;
                const resp_headers: []const std.http.Header = if (next_session) |s| &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "mcp-session-id", .value = s },
                } else &.{
                    .{ .name = "content-type", .value = "application/json" },
                };
                const call_body = if (std.mem.eql(u8, q, "plain"))
                    try arena.print(
                        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[" ++
                            "{{\"type\":\"text\",\"text\":\"plain only\"}}]," ++
                            "\"structuredContent\":null,\"isError\":false}}}}",
                        .{id},
                    )
                else
                    try arena.print(
                        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[" ++
                            "{{\"type\":\"text\",\"text\":\"found {s}\"}}," ++
                            "{{\"type\":\"image\",\"data\":\"\",\"mimeType\":\"image/png\"}}]," ++
                            "\"structuredContent\":{{\"q\":\"{s}\"}},\"isError\":{}}}}}",
                        .{ id, q, q, std.mem.eql(u8, q, "bad") },
                    );
                try request.respond(call_body, .{ .extra_headers = resp_headers });
            } else {
                const err_body = try arena.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"no such method\"}}}}",
                    .{id},
                );
                try request.respond(err_body, .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            }
        }
    }

    /// The parts of a request that the server reads.
    const Given = struct {
        id: ?u64 = null,
        method: []const u8,
        params: Params = .{},

        const Params = struct {
            name: ?[]const u8 = null,
            arguments: struct { q: []const u8 = "" } = .{},
            _meta: ?Meta = null,
        };

        const Meta = struct {
            @"io.modelcontextprotocol/protocolVersion": []const u8,
            @"io.modelcontextprotocol/clientCapabilities": struct {},
            @"io.modelcontextprotocol/clientInfo": struct { name: []const u8, version: []const u8 },
        };
    };

    /// Whether it replied to a `server/discover` request.
    fn refuseDiscover(
        self: *FakeServer,
        arena: Allocator,
        request: *std.http.Server.Request,
        given: Given,
    ) !bool {
        switch (self.versions) {
            .stateless => unreachable,
            .other => |supported| try respondError(arena, request, .bad_request, given, try arena.print(
                "{{\"code\":-32022,\"message\":\"Unsupported protocol version\"," ++
                    "\"data\":{{\"supported\":{s},\"requested\":\"2026-07-28\"}}}}",
                .{supported},
            )),
            .session => |reply| switch (reply) {
                .unknown_method => return false,
                .bad_request => try request.respond("Bad Request: no session ID", .{ .status = .bad_request }),
                .not_found => try request.respond("", .{ .status = .not_found }),
                .broken => try request.respond("oops", .{ .status = .internal_server_error }),
                .silent => try Io.sleep(self.io, .fromSeconds(30), .awake),
            },
        }
        return true;
    }

    fn headerOf(headers: []const std.http.Header, name: []const u8) ?[]const u8 {
        for (headers) |header| if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
        return null;
    }

    fn respondError(
        arena: Allocator,
        request: *std.http.Server.Request,
        status: std.http.Status,
        given: Given,
        failure: []const u8,
    ) !void {
        try respondJson(request, status, try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{s}}}",
            .{ given.id orelse 0, failure },
        ));
    }

    fn respondJson(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
        try request.respond(body, .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    /// The first rule of 2026-07-28 that a request breaks.
    fn requestProblem(arena: Allocator, headers: []const std.http.Header, given: Given) !?[]const u8 {
        const meta = given.params._meta orelse return "no _meta";
        const version = meta.@"io.modelcontextprotocol/protocolVersion";
        if (!std.mem.eql(u8, version, "2026-07-28")) return "wrong version";
        if (headerOf(headers, "mcp-session-id") != null) return "a session ID";
        const version_header = headerOf(headers, "mcp-protocol-version") orelse return "no version header";
        if (!std.mem.eql(u8, version_header, version)) return "wrong version header";
        const method_header = headerOf(headers, "mcp-method") orelse return "no method header";
        if (!std.mem.eql(u8, method_header, given.method)) return "wrong method header";
        const name = given.params.name orelse return null;
        const name_header = headerOf(headers, "mcp-name") orelse return "no name header";
        if (!std.mem.eql(u8, try decodeHeader(arena, name_header), name)) return "wrong name header";
        return null;
    }

    fn decodeHeader(arena: Allocator, value: []const u8) ![]const u8 {
        if (!std.mem.startsWith(u8, value, "=?base64?") or !std.mem.endsWith(u8, value, "?=")) return value;
        const encoded = value["=?base64?".len .. value.len - "?=".len];
        const decoder = std.base64.standard.Decoder;
        const out = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
        try decoder.decode(out, encoded);
        return out;
    }

    fn answerStateless(
        self: *FakeServer,
        arena: Allocator,
        request: *std.http.Server.Request,
        headers: []const std.http.Header,
        given: Given,
    ) !void {
        const id = given.id orelse return request.respond("", .{ .status = .bad_request });
        if (try requestProblem(arena, headers, given)) |problem| {
            const failure = try arena.print("{{\"code\":-32020,\"message\":\"{s}\"}}", .{problem});
            return respondError(arena, request, .bad_request, given, failure);
        }
        const method = given.method;
        const result = if (std.mem.eql(u8, method, "server/discover"))
            "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"]," ++
                "\"capabilities\":{\"tools\":{}},\"instructions\":\"Stateless instructions.\"}"
        else if (std.mem.eql(u8, method, "tools/list") and self.annotated)
            "{\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\",\"properties\":" ++
                "{\"q\":{\"type\":\"string\",\"x-mcp-header\":\"Query\"}}}}," ++
                "{\"name\":\"broken\",\"inputSchema\":{\"type\":\"object\",\"properties\":" ++
                "{\"q\":{\"type\":\"string\",\"x-mcp-header\":\"\"}}}}]}"
        else if (std.mem.eql(u8, method, "tools/list"))
            "{\"resultType\":\"complete\",\"tools\":[" ++
                "{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}," ++
                "{\"name\":\"s\\u00fcche\",\"inputSchema\":{\"type\":\"object\"}}]}"
        else if (std.mem.eql(u8, method, "tools/call")) called: {
            const q = given.params.arguments.q;
            if (std.mem.eql(u8, q, "wait")) try Io.sleep(self.io, .fromSeconds(10), .awake);
            if (std.mem.eql(u8, q, "ask")) break :called "{\"resultType\":\"input_required\",\"inputRequests\":[]}";
            break :called try arena.print(
                "{{\"resultType\":\"complete\",\"content\":[{{\"type\":\"text\",\"text\":\"{s} found {s}{s}\"}}]}}",
                .{ given.params.name orelse "", q, headerOf(headers, "mcp-param-query") orelse "" },
            );
        } else {
            const failure = "{\"code\":-32601,\"message\":\"Method not found\"}";
            return respondError(arena, request, .not_found, given, failure);
        };
        const body = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}";
        try respondJson(request, .ok, try arena.print(body, .{ id, result }));
    }

    fn answerOAuth(
        self: *FakeServer,
        arena: Allocator,
        req: *std.http.Server.Request,
        target: []const u8,
    ) !void {
        const base = self.baseUrl();
        if (std.mem.eql(u8, target, "/.well-known/custom-prm/mcp")) {
            const body = try arena.print(
                "{{\"resource\":\"{s}/mcp\",\"authorization_servers\":[\"{s}\"]}}",
                .{ base, base },
            );
            try req.respond(body, .{
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        } else if (std.mem.eql(u8, target, "/.well-known/oauth-authorization-server")) {
            const body = try arena.print(
                "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/authorize\"," ++
                    "\"token_endpoint\":\"{s}/token\",\"registration_endpoint\":\"{s}/register\"," ++
                    "\"code_challenge_methods_supported\":[\"S256\"]," ++
                    "\"token_endpoint_auth_methods_supported\":[\"none\"]," ++
                    "\"authorization_response_iss_parameter_supported\":true}}",
                .{ base, base, base, base },
            );
            try req.respond(body, .{
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        } else if (std.mem.eql(u8, target, "/register")) {
            var b: [2048]u8 = undefined;
            _ = try req.readerExpectNone(&b).discardRemaining();
            try req.respond("{\"client_id\":\"mcp-dcr-1\",\"token_endpoint_auth_method\":\"none\"}", .{
                .status = .created,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        } else if (std.mem.eql(u8, target, "/token")) {
            var b: [4096]u8 = undefined;
            const raw = try req.readerExpectNone(&b).allocRemaining(arena, .limited(64 * 1024));
            if (std.mem.find(u8, raw, "grant_type=refresh_token") != null) {
                _ = self.refresh_count.fetchAdd(1, .monotonic);
                const cfg = blk: {
                    const guard = self.lock.lock(self.io);
                    defer guard.unlock(self.io);
                    break :blk .{ .reject = self.reject_refresh, .delay_ms = self.refresh_delay_ms };
                };
                if (cfg.delay_ms > 0) self.io.sleep(
                    .fromMilliseconds(cfg.delay_ms),
                    .awake,
                ) catch {}; // ziglint-ignore: Z026
                if (cfg.reject) {
                    try req.respond("{\"error\":\"invalid_grant\"}", .{ .status = .bad_request });
                } else {
                    const tok_body =
                        "{\"access_token\":\"acc-2\",\"refresh_token\":\"ref-2\"," ++
                        "\"token_type\":\"Bearer\",\"expires_in\":3600}";
                    try req.respond(tok_body, .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    });
                }
            } else {
                const tok_body =
                    "{\"access_token\":\"acc-1\",\"refresh_token\":\"ref-1\"," ++
                    "\"token_type\":\"Bearer\",\"expires_in\":3600}";
                try req.respond(tok_body, .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            }
        } else {
            try req.respond("not found", .{ .status = .not_found });
        }
    }

    fn copyInto(buffer: []u8, text: []const u8) ![]const u8 {
        if (text.len > buffer.len) return error.NoSpaceLeft;
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }

    fn expireSession(self: *FakeServer) void {
        const guard = self.lock.lock(self.io);
        defer guard.unlock(self.io);
        self.live_session += 1;
        self.check_session = true;
    }

    fn requests(self: *FakeServer) []const u8 {
        const guard = self.lock.lock(self.io);
        defer guard.unlock(self.io);
        return self.seen.items;
    }
};

const Notices = struct {
    io: Io,
    texts: Locked(std.ArrayList([]const u8)) = .init(.empty),

    fn notify(self: *Notices) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, _: tools.Notify.Level, text: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        const guard = self.texts.lock(self.io);
        defer guard.unlock(self.io);
        const duped = testing.allocator.dupe(u8, text) catch return;
        guard.value.append(testing.allocator, duped) catch {
            testing.allocator.free(duped);
            return;
        };
        guard.broadcast(self.io);
    }

    fn waitForSubstring(self: *Notices, needle: []const u8, start_index: usize) ![]const u8 {
        const deadline = Io.Clock.awake.now(self.io).addDuration(.fromSeconds(5));
        const guard = self.texts.lock(self.io);
        defer guard.unlock(self.io);
        while (true) {
            for (guard.value.items[start_index..]) |item| {
                if (std.mem.find(u8, item, needle) != null) return item;
            }
            const now = Io.Clock.awake.now(self.io);
            if (now.nanoseconds >= deadline.nanoseconds) return error.Timeout;
            const rem = Io.Duration.fromNanoseconds(deadline.nanoseconds - now.nanoseconds);
            guard.waitTimeout(
                self.io,
                .{ .duration = .{ .raw = rem, .clock = .awake } },
            ) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
        }
    }

    fn count(self: *Notices) usize {
        const guard = self.texts.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.items.len;
    }

    fn deinit(self: *Notices) void {
        for (self.texts.inner.items) |text| testing.allocator.free(text);
        self.texts.inner.deinit(testing.allocator);
        self.* = undefined;
    }
};

fn settled(servers: *Servers) void {
    var abort: Latch = .{};
    servers.dynamic().settle(servers, &abort, .fromSeconds(10));
}

test "MCP handshake discovers prefixed tools and executes tool calls" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TEAM", "core");
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "work",
        .transport = .{ .http = .{
            .url = fake.url(),
            .headers = &.{.{ .name = "x-team", .value = "${TEAM}" }},
        } },
        .tools = &.{ "search", "drop.all" },
    }}, &env, .{});
    defer servers.deinit();
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    servers.start(notices.notify());
    settled(servers);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(2, listed.len);
    var live = registry.Registry.empty;
    live.dynamic = servers.dynamic();
    live.dynamic.?.list = struct {
        fn unavailable(_: *anyopaque, _: Allocator) Allocator.Error![]const *const Tool {
            return error.OutOfMemory;
        }
    }.unavailable;
    try testing.expect(live.hasNamespace("work"));
    try testing.expect(!live.hasNamespace("wor"));
    try testing.expectEqual(listed[0], live.find("work__search").?);
    try testing.expectEqual(null, live.find("work__missing"));
    try testing.expectEqualStrings("work__search", listed[0].name);
    try testing.expectEqualStrings("Finds things.", listed[0].description);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}",
        listed[0].result_json,
    );
    try testing.expectEqualStrings("", listed[1].result_json);
    try testing.expectEqual(tools.Visibility.lua, listed[0].visibility);
    try testing.expect(listed[0].collapse);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}",
        listed[0].parameters_json,
    );
    try testing.expectEqualStrings("Search", listed[0].annotations.title.?);
    try testing.expectEqual(@as(?bool, true), listed[0].annotations.read_only);
    try testing.expectEqual(@as(?bool, false), listed[0].annotations.destructive);
    try testing.expectEqual(@as(?bool, true), listed[0].annotations.idempotent);
    try testing.expectEqual(@as(?bool, false), listed[0].annotations.open_world);
    try testing.expect(listed[0].isReadOnly());
    try testing.expect(listed[0].background);
    try testing.expectEqualStrings("work__drop_all", listed[1].name);
    try testing.expect(!listed[1].background);
    try testing.expectEqual(tools.Visibility.lua, listed[1].visibility);
    try testing.expectEqual(@as(?[]const u8, null), listed[1].annotations.title);
    try testing.expectEqual(@as(?bool, false), listed[1].annotations.read_only);
    try testing.expectEqual(@as(?bool, true), listed[1].annotations.destructive);
    try testing.expectEqual(@as(?bool, null), listed[1].annotations.idempotent);
    try testing.expectEqual(@as(?bool, null), listed[1].annotations.open_world);
    try testing.expect(!listed[1].isReadOnly());

    var abort: Latch = .{};
    const context: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const found = listed[0].execute(listed[0], context, arena, "{\"q\":\"cats\"}");
    try testing.expect(!found.is_error);
    const plain = listed[0].execute(listed[0], context, arena, "{\"q\":\"plain\"}");
    try testing.expect(!plain.is_error);
    try testing.expectEqualStrings("plain only", plain.text);
    try testing.expectEqualStrings("", plain.details_json);
    try testing.expectEqualStrings("found cats\n[image left out]", found.text);
    try testing.expectEqualStrings("{\"q\":\"cats\"}", found.details_json);
    try testing.expect(listed[0].execute(listed[0], context, arena, "{\"q\":\"bad\"}").is_error);

    try testing.expectEqualStrings(
        \\server/discover - core
        \\initialize - core
        \\notifications/initialized s-1 core
        \\tools/list s-1 core
        \\tools/list s-1 core
        \\tools/call s-1 core
        \\tools/call s-1 core
        \\tools/call s-1 core
        \\
    , fake.requests());
    try testing.expectEqual(0, notices.count());

    // Explicit visibility and description on Server override defaults and initialize instructions.
    fake.instructions = "Server instructions from initialize.\nSecond line.";
    const inst_servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{
            .name = "inst_srv",
            .transport = .{ .http = .{
                .url = try arena.print("{s}/mcp", .{fake.baseUrl()}),
                .headers = &.{.{ .name = "authorization", .value = "Bearer tok" }},
            } },
        }},
        &env,
        .{},
    );
    defer inst_servers.deinit();
    inst_servers.start(null);
    settled(inst_servers);
    const inst_listed = try inst_servers.dynamic().list(inst_servers, arena);
    try testing.expectEqual(3, inst_listed.len);
    for (inst_listed) |tool| {
        try testing.expectEqualStrings(
            "Server instructions from initialize.\nSecond line.",
            tool.namespace_description.?,
        );
    }

    const both_servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{
            .name = "direct_srv",
            .transport = .{ .http = .{
                .url = try arena.print("{s}/mcp", .{fake.baseUrl()}),
                .headers = &.{.{ .name = "authorization", .value = "Bearer tok" }},
            } },
            .visibility = .both,
            .collapse = false,
            .description = "Configured summary.",
            .icon = "cloud",
        }},
        &env,
        .{},
    );
    defer both_servers.deinit();
    both_servers.start(null);
    settled(both_servers);
    const both_listed = try both_servers.dynamic().list(both_servers, arena);
    try testing.expectEqual(3, both_listed.len);
    for (both_listed) |tool| {
        try testing.expectEqual(tools.Visibility.both, tool.visibility);
        try testing.expect(!tool.collapse);
        try testing.expectEqualStrings("Configured summary.", tool.namespace_description.?);
        try testing.expectEqualStrings("cloud", tool.icon.?);
    }
}

/// The servers of a config that holds only `fake`, named `work`, once it has connected or failed.
fn connected(io: Io, fake: *const FakeServer, notify: ?tools.Notify, options: Servers.Options) !*Servers {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        io,
        &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
        &env,
        options,
    );
    servers.start(notify);
    settled(servers);
    return servers;
}

test "MCP tools of a 2026-07-28 server are listed and called without a session" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.versions = .stateless;
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    const servers = try connected(testing.io, &fake, notices.notify(), .{});
    defer servers.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(0, notices.count());
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("Stateless instructions.", listed[0].namespace_description orelse "");

    var abort: Latch = .{};
    const context: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const found = listed[0].execute(listed[0], context, arena, "{\"q\":\"cats\"}");
    try testing.expectEqualStrings("search found cats", found.text);
    const encoded = listed[1].execute(listed[1], context, arena, "{\"q\":\"cats\"}");
    try testing.expectEqualStrings("s\u{fc}che found cats", encoded.text);
    const asked = listed[0].execute(listed[0], context, arena, "{\"q\":\"ask\"}");
    try testing.expect(asked.is_error);
    try testing.expectEqualStrings("tools/call: the server requires input, which jig does not support", asked.text);
    try testing.expectEqualStrings(
        \\server/discover - -
        \\tools/list - -
        \\tools/call - -
        \\tools/call - -
        \\tools/call - -
        \\
    , fake.requests());
}

test "an MCP tool call repeats the arguments that x-mcp-header marks in headers" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.versions = .stateless;
    fake.annotated = true;
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    const servers = try connected(testing.io, &fake, notices.notify(), .{});
    defer servers.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(1, listed.len);
    try testing.expectEqual(1, notices.count());
    try testing.expectEqualStrings(
        "MCP server work: the tool broken is not available because its x-mcp-header annotations are not valid",
        notices.texts.inner.items[0],
    );
    var abort: Latch = .{};
    const context: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const found = listed[0].execute(listed[0], context, arena, "{\"q\":\"cats\"}");
    try testing.expectEqualStrings("search found catscats", found.text);
}

test "MCP x-mcp-header annotations are valid only on primitive properties that no other keyword contains" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const invalid = [_][]const u8{
        \\{"x-mcp-header":"A","type":"string"}
        ,
        \\{"properties":{"a":{"type":"string","x-mcp-header":""}}}
        ,
        \\{"properties":{"a":{"type":"string","x-mcp-header":"A B"}}}
        ,
        \\{"properties":{"a":{"type":"string","x-mcp-header":7}}}
        ,
        \\{"properties":{"a":{"type":"number","x-mcp-header":"A"}}}
        ,
        \\{"properties":{"a":{"x-mcp-header":"A"}}}
        ,
        \\{"properties":{"a":{"type":"string","x-mcp-header":"A"},"b":{"type":"string","x-mcp-header":"a"}}}
        ,
        \\{"properties":{"a":{"type":"array","items":{"type":"string","x-mcp-header":"A"}}}}
        ,
        \\{"anyOf":[{"properties":{"a":{"type":"string","x-mcp-header":"A"}}}]}
        ,
    };
    for (invalid) |text| {
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        try testing.expectError(error.InvalidAnnotation, HeaderParam.collect(arena, schema));
    }

    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"properties":{"region":{"type":"string","x-mcp-header":"Region"},"plain":{"type":"string"},
        \\"options":{"type":"object","properties":{"limit":{"type":"integer","x-mcp-header":"Limit"},
        \\"dry":{"type":"boolean","x-mcp-header":"Dry"},"tag":{"type":"string","x-mcp-header":"Tag"}}}}}
    , .{});
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"region":" us ","plain":"x","options":{"limit":-7,"dry":false,"tag":null}}
    , .{});
    const headers = try HeaderParam.headers(arena, try HeaderParam.collect(arena, schema), arguments);
    var text: std.ArrayList(u8) = .empty;
    for (headers) |header| try text.print(arena, "{s}: {s}\n", .{ header.name, header.value });
    try testing.expectEqualStrings(
        \\Mcp-Param-Region: =?base64?IHVzIA==?=
        \\Mcp-Param-Limit: -7
        \\Mcp-Param-Dry: false
        \\
    , text.items);
}

test "an interrupted call to a 2026-07-28 MCP server closes its request without a cancel notification" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.versions = .stateless;
    const servers = try connected(testing.io, &fake, null, .{});
    defer servers.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = (try servers.dynamic().list(servers, arena))[0];

    var abort: Latch = .{};
    var interrupting = try testing.io.concurrent(interruptCall, .{ testing.io, &fake, &abort });
    defer interrupting.cancel(testing.io);
    const result = tool.execute(
        tool,
        .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } },
        arena,
        "{\"q\":\"wait\"}",
    );
    try testing.expectEqualStrings("aborted by user", result.text);
    try testing.expectEqualStrings(
        \\server/discover - -
        \\tools/list - -
        \\tools/call - -
        \\
    , fake.requests());
}

/// Sets `abort` once `fake` has received a tool call.
fn interruptCall(io: Io, fake: *FakeServer, abort: *Latch) void {
    while (true) {
        const received = blk: {
            const guard = fake.lock.lock(io);
            defer guard.unlock(io);
            break :blk std.mem.find(u8, fake.seen.items, "tools/call") != null;
        };
        if (received) return abort.set(io);
        Io.sleep(io, .fromMilliseconds(1), .awake) catch return;
    }
}

test "MCP starts a session with a server that does not support 2026-07-28" {
    const refusals: []const FakeServer.Versions = &.{
        .{ .session = .unknown_method },
        .{ .session = .bad_request },
        .{ .session = .not_found },
        .{ .session = .broken },
        .{ .session = .silent },
        .{ .other = "[\"2025-11-25\",\"2027-01-01\"]" },
    };
    for (refusals) |versions| {
        var fake: FakeServer = undefined;
        try fake.start(testing.io);
        defer fake.deinit();
        fake.versions = versions;
        var notices: Notices = .{ .io = testing.io };
        defer notices.deinit();
        const servers = try connected(testing.io, &fake, notices.notify(), .{
            .discover_timeout = if (std.meta.eql(versions, .{ .session = .silent }))
                .fromMilliseconds(100)
            else
                .fromSeconds(30),
        });
        defer servers.deinit();
        try testing.expectEqual(0, notices.count());
        try testing.expectEqualStrings(
            \\server/discover - -
            \\initialize - -
            \\notifications/initialized s-1 -
            \\tools/list s-1 -
            \\tools/list s-1 -
            \\
        , fake.requests());
    }
}

test "an MCP server without a protocol version that jig supports cannot be used" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.versions = .{ .other = "[\"2027-01-01\"]" };
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    const servers = try connected(testing.io, &fake, notices.notify(), .{});
    defer servers.deinit();
    try testing.expectEqualStrings("server/discover - -\n", fake.requests());
    try testing.expectEqual(1, notices.count());
    try testing.expectEqualStrings(
        "the MCP server work cannot be used: it supports none of jig's MCP protocol versions",
        notices.texts.inner.items[0],
    );
}

test "an MCP header value that is not plain text is encoded as Base64" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "us-west1", "us-west1" },
        .{ "a b", "a b" },
        .{ "Hello, \u{4e16}\u{754c}", "=?base64?SGVsbG8sIOS4lueVjA==?=" },
        .{ " padded ", "=?base64?IHBhZGRlZCA=?=" },
        .{ "line1\nline2", "=?base64?bGluZTEKbGluZTI=?=" },
        .{ "=?base64?literal?=", "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try headerValue(arena, case[0]));
}

fn unstarted(io: Io, names: []const []const u8) !*Servers {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var configs: [2]Server = undefined;
    for (names, configs[0..names.len]) |name, *made| {
        made.* = .{ .name = name, .transport = .{ .http = .{ .url = "http://127.0.0.1:1/mcp" } } };
    }
    return Servers.init(testing.allocator, io, configs[0..names.len], &env, .{});
}

fn finishConnecting(servers: *Servers) void {
    servers.connections[0].enter(.ready);
    servers.connections[1].enter(.failed);
}

test "settle waits until no server is connecting" {
    const servers = try unstarted(testing.io, &.{ "one", "two" });
    defer servers.deinit();
    var task = try testing.io.concurrent(finishConnecting, .{servers});
    defer task.cancel(testing.io);
    var abort: Latch = .{};
    servers.dynamic().settle(servers, &abort, .fromSeconds(60));
    try testing.expect(!servers.anyConnecting());
}

fn interrupt(io: Io, abort: *Latch) void {
    abort.set(io);
}

test "an interrupt ends settle while a server connects" {
    const servers = try unstarted(testing.io, &.{"slow"});
    defer servers.deinit();
    var abort: Latch = .{};
    var task = try testing.io.concurrent(interrupt, .{ testing.io, &abort });
    defer task.cancel(testing.io);
    servers.dynamic().settle(servers, &abort, .fromSeconds(60));
    try testing.expect(servers.anyConnecting());
}

test "an interrupt ends a call that waits for its server" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
        &env,
        .{},
    );
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = (try servers.dynamic().list(servers, arena))[0];

    var abort: Latch = .{};
    const Interrupt = struct {
        fn after(io: Io, set: *Latch) void {
            Io.sleep(io, .fromMilliseconds(100), .awake) catch return;
            set.set(io);
        }
    };
    var interrupting = try testing.io.concurrent(Interrupt.after, .{ testing.io, &abort });
    defer interrupting.cancel(testing.io);
    const result = tool.execute(
        tool,
        .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } },
        arena,
        "{\"q\":\"wait\"}",
    );
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("aborted by user", result.text);
}

test "unreachable MCP server or unset header env var reports notice with no tools" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(testing.allocator, testing.io, &.{
        .{ .name = "gone", .transport = .{ .http = .{ .url = "http://127.0.0.1:1/mcp" } } },
        .{
            .name = "secret",
            .transport = .{ .http = .{
                .url = "http://127.0.0.1:1/mcp",
                .headers = &.{.{ .name = "authorization", .value = "Bearer ${NOPE_TOKEN}" }},
            } },
        },
    }, &env, .{});
    defer servers.deinit();
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    servers.start(notices.notify());
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(0, (try servers.dynamic().list(servers, arena_state.allocator())).len);
    try testing.expectEqual(2, notices.count());
    const both = try std.mem.join(testing.allocator, "|", notices.texts.inner.items);
    defer testing.allocator.free(both);
    try testing.expect(std.mem.find(u8, both, "the MCP server gone cannot be used: ") != null);
    const expected_missing =
        "the MCP server secret cannot be used: its header authorization needs ${NOPE_TOKEN}, which is not set";
    try testing.expect(std.mem.find(u8, both, expected_missing) != null);
}

test "MCP rejects invalid URLs and headers without leaking secret values" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("BAD_SECRET", "top\r\nsecret");
    const servers = try Servers.init(testing.allocator, testing.io, &.{
        .{ .name = "scheme", .transport = .{ .http = .{ .url = "ftp://example.com/mcp" } } },
        .{
            .name = "empty_hdr",
            .transport = .{ .http = .{
                .url = "http://127.0.0.1:1/mcp",
                .headers = &.{.{ .name = "", .value = "x" }},
            } },
        },
        .{
            .name = "crlf_hdr",
            .transport = .{ .http = .{
                .url = "http://127.0.0.1:1/mcp",
                .headers = &.{.{ .name = "authorization", .value = "Bearer ${BAD_SECRET}" }},
            } },
        },
    }, &env, .{});
    defer servers.deinit();
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    servers.start(notices.notify());
    settled(servers);

    try testing.expectEqual(3, notices.count());
    for (notices.texts.inner.items) |notice| {
        try testing.expect(std.mem.find(u8, notice, "top") == null);
        try testing.expect(std.mem.find(u8, notice, "secret") == null);
    }
    const all = try std.mem.join(testing.allocator, "|", notices.texts.inner.items);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.find(u8, all, "the MCP server scheme cannot be used: its url is not valid") != null);
    const bad_name = "the MCP server empty_hdr cannot be used: a header name is not valid";
    const bad_val = "the MCP server crlf_hdr cannot be used: the value of its header authorization is not valid";
    try testing.expect(std.mem.find(u8, all, bad_name) != null);
    try testing.expect(std.mem.find(u8, all, bad_val) != null);
}

test "MCP tools/list stops on repeated nextCursor" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.repeat_cursor = true;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
        &env,
        .{},
    );
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const listed = try servers.dynamic().list(servers, arena_state.allocator());
    try testing.expectEqual(2, listed.len);
}

test "MCP concurrent tool calls update mcp-session-id safely without leaking" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.rotate_session = true;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
        &env,
        .{},
    );
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tool = (try servers.dynamic().list(servers, arena_state.allocator()))[0];

    const Runner = struct {
        fn run(io: Io, t: *const Tool) void {
            var local_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer local_arena.deinit();
            var abort: Latch = .{};
            const ctx: tools.Context = .{ .env = .{ .io = io, .environ = .empty }, .call = .{ .abort = &abort } };
            const res = t.execute(t, ctx, local_arena.allocator(), "{\"q\":\"ok\"}");
            std.debug.assert(!res.is_error);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(testing.io);
    for (0..6) |_| group.concurrent(testing.io, Runner.run, .{ testing.io, tool }) catch Runner.run(testing.io, tool);
    try group.await(testing.io);
}

test "MCP starts a new session and retries once when the server answers 404 for the session" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
        &env,
        .{},
    );
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = (try servers.dynamic().list(servers, arena))[0];
    var abort: Latch = .{};
    const ctx: tools.Context = .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } };
    const listed_len = fake.requests().len;

    fake.expireSession();
    const renewed = tool.execute(tool, ctx, arena, "{\"q\":\"cats\"}");
    try testing.expect(!renewed.is_error);
    try testing.expectEqualStrings("found cats\n[image left out]", renewed.text);
    try testing.expectEqualStrings(
        \\tools/call s-1 -
        \\initialize - -
        \\notifications/initialized s-2 -
        \\tools/call s-2 -
        \\
    , fake.requests()[listed_len..]);

    const renewed_len = fake.requests().len;
    {
        const guard = fake.lock.lock(testing.io);
        defer guard.unlock(testing.io);
        fake.lose_calls = true;
    }
    const lost = tool.execute(tool, ctx, arena, "{\"q\":\"dogs\"}");
    try testing.expect(lost.is_error);
    try testing.expect(std.mem.find(u8, lost.text, "HTTP 404") != null);
    try testing.expectEqualStrings(
        \\tools/call s-2 -
        \\initialize - -
        \\notifications/initialized s-2 -
        \\tools/call s-2 -
        \\
    , fake.requests()[renewed_len..]);
}

fn extractQueryParam(arena: Allocator, url: []const u8, key: []const u8) ![]const u8 {
    const q = std.mem.findScalar(u8, url, '?') orelse return error.MissingParam;
    var pairs = std.mem.splitScalar(u8, url[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            const val = pair[eq + 1 ..];
            while (i < val.len) : (i += 1) {
                if (val[i] == '%' and i + 2 < val.len) {
                    const hi = try std.fmt.charToDigit(val[i + 1], 16);
                    const lo = try std.fmt.charToDigit(val[i + 2], 16);
                    try out.append(arena, (hi << 4) | lo);
                    i += 2;
                } else {
                    try out.append(arena, val[i]);
                }
            }
            return out.items;
        }
    }
    return error.MissingParam;
}

fn hitCallbackUrl(io: Io, url: []const u8) !void {
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{});
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead();
    var buf: [1024]u8 = undefined;
    _ = try resp.reader(&buf).discardRemaining();
}

test "MCP OAuth in-session login, silent 401 refresh, and disconnect re-auth notice" {
    const cases = [_]struct {
        versions: FakeServer.Versions,
        tools: usize,
        before: []const u8,
        after: []const u8 = "",
        reopened: []const u8,
    }{
        .{
            .versions = .{ .session = .unknown_method },
            .tools = 3,
            .before = "found",
            .after = "\n[image left out]",
            .reopened = "initialize - -\n",
        },
        .{
            .versions = .stateless,
            .tools = 2,
            .before = "search found",
            .reopened = "server/discover - -\n",
        },
    };
    for (cases) |case| {
        var fake: FakeServer = undefined;
        try fake.start(testing.io);
        defer fake.deinit();
        fake.versions = case.versions;
        fake.required_token = "acc-1";

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
        const auth_path = try Io.Dir.path.join(arena, &.{ root, "auth.json" });

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        const servers = try Servers.init(
            testing.allocator,
            testing.io,
            &.{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }},
            &env,
            .{ .auth_path = auth_path, .login_timeout = .fromSeconds(5) },
        );
        defer servers.deinit();
        var notices: Notices = .{ .io = testing.io };
        defer notices.deinit();
        servers.start(notices.notify());

        settled(servers);
        const login_notice = try notices.waitForSubstring("MCP server work requires login: ", 0);
        const url_start = std.mem.find(u8, login_notice, "http://").?;
        const auth_url = login_notice[url_start..];
        const redir = try extractQueryParam(arena, auth_url, "redirect_uri");
        const state = try extractQueryParam(arena, auth_url, "state");
        const cb_url = try arena.print("{s}?code=ok&state={s}&iss={s}", .{ redir, state, fake.baseUrl() });
        try hitCallbackUrl(testing.io, cb_url);

        _ = try notices.waitForSubstring("MCP server work connected", 0);
        const listed = try servers.dynamic().list(servers, arena);
        try testing.expectEqual(case.tools, listed.len);

        const saved = try auth.load(arena, testing.io, auth_path);
        try testing.expectEqualStrings("acc-1", saved.map.get(fake.url()).?.kind.oauth.access);

        {
            const guard = fake.lock.lock(testing.io);
            defer guard.unlock(testing.io);
            fake.required_token = "acc-2";
        }
        var abort: Latch = .{};
        const ctx: tools.Context = .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } };
        const refreshed_call = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"cats\"}");
        try testing.expect(!refreshed_call.is_error);
        try testing.expectEqualStrings(
            try arena.print("{s} cats{s}", .{ case.before, case.after }),
            refreshed_call.text,
        );

        const saved2 = try auth.load(arena, testing.io, auth_path);
        try testing.expectEqualStrings("acc-2", saved2.map.get(fake.url()).?.kind.oauth.access);

        const notice_count = notices.count();
        {
            const guard = fake.lock.lock(testing.io);
            defer guard.unlock(testing.io);
            fake.required_token = "acc-1";
            fake.reject_refresh = true;
        }
        const failed_call = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"dogs\"}");
        try testing.expect(failed_call.is_error);
        try testing.expect(std.mem.find(u8, failed_call.text, "MCP server work disconnected") != null);
        _ = try notices.waitForSubstring("MCP server work: token refresh failed", notice_count);

        const relogin_len = fake.requests().len;
        const relogin = try notices.waitForSubstring("MCP server work requires login: ", notice_count);
        const url2 = relogin[std.mem.find(u8, relogin, "http://").?..];
        const redir2 = try extractQueryParam(arena, url2, "redirect_uri");
        const state2 = try extractQueryParam(arena, url2, "state");
        try hitCallbackUrl(
            testing.io,
            try arena.print("{s}?code=ok&state={s}&iss={s}", .{ redir2, state2, fake.baseUrl() }),
        );
        _ = try notices.waitForSubstring("MCP server work reconnected", notice_count);
        try testing.expect(std.mem.find(u8, fake.requests()[relogin_len..], case.reopened) != null);

        const after_relogin = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"birds\"}");
        try testing.expect(!after_relogin.is_error);
        try testing.expectEqualStrings(
            try arena.print("{s} birds{s}", .{ case.before, case.after }),
            after_relogin.text,
        );

        {
            const guard = fake.lock.lock(testing.io);
            defer guard.unlock(testing.io);
            fake.reject_refresh = false;
            fake.required_token = "acc-2";
        }
        const refreshed_again = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"fish\"}");
        try testing.expect(!refreshed_again.is_error);
        try testing.expectEqualStrings(
            try arena.print("{s} fish{s}", .{ case.before, case.after }),
            refreshed_again.text,
        );
    }
}

test "MCP OAuth serializes concurrent refreshes across sessions and adopts disk tokens after refresh_failed" {
    var fake: FakeServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    fake.required_token = "acc-1";
    fake.refresh_delay_ms = 50;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const auth_path = try Io.Dir.path.join(arena, &.{ root, "auth.json" });

    const now_ms: i64 = @intCast(Io.Clock.real.now(testing.io).toMilliseconds());
    const initial: oauth.Grant = .{
        .access = "acc-1",
        .refresh = "ref-1",
        .expires = now_ms + 3_600_000,
        .issuer = fake.baseUrl(),
        .resource = fake.url(),
        .token_endpoint = try arena.print("{s}/token", .{fake.baseUrl()}),
        .client_id = "mcp-dcr-1",
        .token_auth_method = "none",
    };
    try auth.saveEntry(testing.allocator, testing.io, auth_path, fake.url(), .{ .kind = .{ .oauth = initial } });

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const specs = [_]Server{.{ .name = "work", .transport = .{ .http = .{ .url = fake.url() } } }};
    const servers_a = try Servers.init(testing.allocator, testing.io, &specs, &env, .{ .auth_path = auth_path });
    defer servers_a.deinit();
    const servers_b = try Servers.init(testing.allocator, testing.io, &specs, &env, .{ .auth_path = auth_path });
    defer servers_b.deinit();
    var notices_a: Notices = .{ .io = testing.io };
    defer notices_a.deinit();
    var notices_b: Notices = .{ .io = testing.io };
    defer notices_b.deinit();
    servers_a.start(notices_a.notify());
    servers_b.start(notices_b.notify());
    settled(servers_a);
    settled(servers_b);

    const tools_a = try servers_a.dynamic().list(servers_a, arena);
    const tools_b = try servers_b.dynamic().list(servers_b, arena);

    // Expire acc-1 simultaneously for both sessions: only one HTTP refresh should occur.
    {
        const guard = fake.lock.lock(testing.io);
        defer guard.unlock(testing.io);
        fake.required_token = "acc-2";
    }
    const CallRunner = struct {
        fn run(io: Io, tool: *const Tool) bool {
            var local_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer local_arena.deinit();
            var abort: Latch = .{};
            const ctx: tools.Context = .{ .env = .{ .io = io, .environ = .empty }, .call = .{ .abort = &abort } };
            const res = tool.execute(tool, ctx, local_arena.allocator(), "{\"q\":\"sync\"}");
            return !res.is_error and std.mem.eql(u8, res.text, "found sync\n[image left out]");
        }
    };
    var fut_a = try testing.io.concurrent(CallRunner.run, .{ testing.io, tools_a[0] });
    var fut_b = try testing.io.concurrent(CallRunner.run, .{ testing.io, tools_b[0] });
    try testing.expect(fut_a.await(testing.io));
    try testing.expect(fut_b.await(testing.io));
    try testing.expectEqual(@as(u32, 1), fake.refresh_count.load(.monotonic));

    // Even after refresh_failed is latched on servers_a, adopting a fresh token

    // from auth.json recovers without re-login.
    {
        const auth_guard = servers_a.connections[0].auth.lock(testing.io);
        defer auth_guard.unlock(testing.io);
        auth_guard.value.refresh_failed = true;
    }
    {
        const guard = fake.lock.lock(testing.io);
        defer guard.unlock(testing.io);
        fake.required_token = "acc-3";
        fake.reject_refresh = true;
    }
    var external = initial;
    external.access = "acc-3";
    external.refresh = "ref-3";
    external.expires = now_ms + 7_200_000;
    try auth.saveEntry(testing.allocator, testing.io, auth_path, fake.url(), .{ .kind = .{ .oauth = external } });

    var abort: Latch = .{};
    const ctx: tools.Context = .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } };
    const adopted = tools_a[0].execute(tools_a[0], ctx, arena, "{\"q\":\"disk\"}");
    try testing.expect(!adopted.is_error);
    try testing.expectEqualStrings("found disk\n[image left out]", adopted.text);
}

test "MCP stdio server handles handshake, ping, calls, abort, crash auto-restart, and shutdown" {
    const script =
        "while IFS= read -r line; do\n" ++
        "  case \"$line\" in\n" ++
        "    *'\"method\":\"initialize\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/list\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":999,\"method\":\"ping\"}\\n'\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"tools\":[{\"name\":\"echo\",\"description\":\"Echoes\"," ++
        "\"inputSchema\":{\"type\":\"object\"}}]}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/call\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      case \"$line\" in\n" ++
        "        *'\"crash\"'*) echo \"boom on stderr\" >&2; exit 1 ;;\n" ++
        "        *'\"wait\"'*) sleep 10 ;;\n" ++
        "        *) printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"content\":[{\"type\":\"text\",\"text\":\"pid=%s env=%s\"}]}}\\n' \"$id\" \"$$\" \"$MY_TOKEN\" ;;\n" ++
        "      esac\n" ++
        "      ;;\n" ++
        "  esac\n" ++
        "done\n";

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("SRC_TOK", "hello42");

    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "local",
        .transport = .{ .stdio = .{
            .command = &.{ "/bin/sh", "-c", script },
            .env = &.{.{ .name = "MY_TOKEN", .value = "${SRC_TOK}" }},
            .sandbox = .disabled,
        } },
    }}, &env, .{ .shutdown_wait = .fromMilliseconds(200) });
    defer servers.deinit();
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    servers.start(notices.notify());
    settled(servers);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("local__echo", listed[0].name);
    try testing.expectEqual(0, notices.count());

    var abort: Latch = .{};
    const ctx: tools.Context = .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } };
    const first = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"ok\"}");
    try testing.expect(!first.is_error);
    try testing.expect(std.mem.find(u8, first.text, "env=hello42") != null);

    const crashed = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"crash\"}");
    try testing.expect(crashed.is_error);
    try testing.expect(std.mem.find(u8, crashed.text, "boom on stderr") == null);
    _ = try notices.waitForSubstring("MCP server local stderr: boom on stderr", 0);

    const after_restart = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"ok\"}");
    try testing.expect(!after_restart.is_error);
    try testing.expect(!std.mem.eql(u8, first.text, after_restart.text));
    try testing.expect(std.mem.find(u8, after_restart.text, "env=hello42") != null);

    const Interrupt = struct {
        fn after(io: Io, set: *Latch) void {
            Io.sleep(io, .fromMilliseconds(100), .awake) catch return;
            set.set(io);
        }
    };
    var interrupting = try testing.io.concurrent(Interrupt.after, .{ testing.io, &abort });
    defer interrupting.cancel(testing.io);
    const aborted = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"wait\"}");
    try testing.expect(aborted.is_error);
    try testing.expectEqualStrings("aborted by user", aborted.text);
}

test "MCP stdio shutdown escalates to SIGKILL when server ignores stdin EOF and SIGTERM" {
    const stubborn =
        "trap '' TERM\n" ++
        "while IFS= read -r line; do\n" ++
        "  case \"$line\" in\n" ++
        "    *'\"method\":\"initialize\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/list\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"tools\":[]}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "  esac\n" ++
        "done\n" ++
        "sleep 30\n";
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "stubborn",
        .transport = .{ .stdio = .{
            .command = &.{ "/bin/sh", "-c", stubborn },
            .sandbox = .disabled,
        } },
    }}, &env, .{ .shutdown_wait = .fromMilliseconds(50) });
    servers.start(null);
    settled(servers);
    const pid = servers.connections[0].stdio.?.state.inner.child.?.id.?;
    const started = Io.Clock.awake.now(testing.io);
    servers.deinit();
    const elapsed_ms = started.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(elapsed_ms < 2000);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
}

fn stubbornMain(context: *helpers.Sim.Program.Context) u8 {
    stubbornServe(context) catch return 1;
    context.io.sleep(.fromSeconds(30), .awake) catch return 1;
    return 0;
}

fn stubbornServe(context: *helpers.Sim.Program.Context) !void {
    const Request = struct { id: ?u64 = null, method: []const u8 };
    var in_buffer: [4096]u8 = undefined;
    var reader = context.stdin.reader(context.io, &in_buffer);
    var out_buffer: [512]u8 = undefined;
    var writer = context.stdout.writer(context.io, &out_buffer);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const parsed = try std.json.parseFromSlice(Request, std.heap.smp_allocator, line, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const id = parsed.value.id orelse continue;
        if (std.mem.eql(u8, parsed.value.method, "initialize")) {
            try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":" ++
                "{{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{{\"tools\":{{}}}}}}}}\n", .{id});
        } else if (std.mem.eql(u8, parsed.value.method, "tools/list")) {
            try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"tools\":[]}}}}\n", .{id});
        }
        try writer.interface.flush();
    }
}

test "MCP stdio shutdown waits, sends SIGTERM to the server's group, then SIGKILL" {
    const stubborn: helpers.Sim.Program = .{ .name = "stubborn", .main = stubbornMain, .ends_on_term = false };
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        sim.sim.installPrograms(&.{stubborn});
        const signals = helpers.Sim.signals(&sim.sim);
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();

        const servers = try Servers.init(testing.allocator, io, &.{.{
            .name = "stubborn",
            .transport = .{ .stdio = .{ .command = &.{"stubborn"}, .sandbox = .disabled } },
        }}, &env, .{ .signals = signals });
        servers.start(null);
        settled(servers);
        const pid = servers.connections[0].stdio.?.state.inner.child.?.id.?;
        const started = Io.Clock.awake.now(io);
        servers.deinit();
        try testing.expectEqual(4, started.untilNow(io, .awake).toSeconds());
        try testing.expectError(error.ProcessNotFound, signals.send(.{ .process = pid }, .term));
    }
}

test "MCP toolName sanitizes unsupported characters and caps length at 64" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("my_server__a_b_c", try toolName(arena, "my server", "a.b/c"));
    const long: [100]u8 = @splat('x');
    try testing.expectEqual(64, (try toolName(arena, "s", &long)).len);
}

test "MCP stdio server with inherited sandbox runs even when its executable is in blocked_exec" {
    if (!sandbox.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try helpers.builtJig(arena, testing.io);
    const script =
        "while IFS= read -r line; do\n" ++
        "  case \"$line\" in\n" ++
        "    *'\"method\":\"initialize\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/list\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"tools\":[{\"name\":\"ok\",\"description\":\"ok\"," ++
        "\"inputSchema\":{\"type\":\"object\"}}]}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "  esac\n" ++
        "done\n";

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const policy: sandbox.Policy = .{
        .shims = "/tmp/fake-shims/bin",
        .blocked_exec = &.{"/bin/sh"},
        .env = &.{"PATH"},
    };
    const sb: sandbox.Sandbox = .{
        .policy = policy,
        .cwd = "/tmp",
        .launcher = exe,
        .profile = try policy.profile(arena),
    };
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "shimmed",
        .transport = .{ .stdio = .{
            .command = &.{ "/bin/sh", "-c", script },
            .sandbox = .inherit,
        } },
    }}, &env, .{ .sandbox = &sb, .shutdown_wait = .fromMilliseconds(200) });
    defer servers.deinit();
    var notices: Notices = .{ .io = testing.io };
    defer notices.deinit();
    servers.start(notices.notify());
    settled(servers);

    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("shimmed__ok", listed[0].name);
}

test "MCP stdio server filters inherited env under sandbox, passes explicit env, and resolves relative cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)]);
    const script =
        "while IFS= read -r line; do\n" ++
        "  case \"$line\" in\n" ++
        "    *'\"method\":\"initialize\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/list\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"tools\":[{\"name\":\"info\",\"description\":\"info\"," ++
        "\"inputSchema\":{\"type\":\"object\"}}]}}\\n' \"$id\"\n" ++
        "      ;;\n" ++
        "    *'\"method\":\"tools/call\"'*)\n" ++
        "      id=$(printf '%s' \"$line\" | sed 's/.*\"id\":\\([0-9]*\\).*/\\1/')\n" ++
        "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":" ++
        "{\"content\":[{\"type\":\"text\",\"text\":\"secret=%s explicit=%s cwd=%s\"}]}}\\n' " ++
        "\"$id\" \"$SECRET_LEAK\" \"$EXPLICIT_TOK\" \"$(pwd -P)\"\n" ++
        "      ;;\n" ++
        "  esac\n" ++
        "done\n";

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("SECRET_LEAK", "do-not-pass");
    try env.put("SRC_EXPLICIT", "passed-ok");

    const sb: sandbox.Sandbox = .{
        .policy = .{ .env = &.{"PATH"} },
        .cwd = root,
        .launcher = null,
    };
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "filtered",
        .transport = .{ .stdio = .{
            .command = &.{ "/bin/sh", "-c", script },
            .env = &.{.{ .name = "EXPLICIT_TOK", .value = "${SRC_EXPLICIT}" }},
            .cwd = "sub",
            .sandbox = .inherit,
        } },
    }}, &env, .{ .cwd = root, .sandbox = &sb, .shutdown_wait = .fromMilliseconds(200) });
    defer servers.deinit();
    servers.start(null);
    settled(servers);

    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(@as(usize, 1), listed.len);
    var abort: Latch = .{};
    const ctx: tools.Context = .{ .env = .{ .io = testing.io, .environ = .empty }, .call = .{ .abort = &abort } };
    const result = listed[0].execute(listed[0], ctx, arena, "{}");
    try testing.expect(!result.is_error);
    const expected_cwd = try Io.Dir.path.join(arena, &.{ root, "sub" });
    try testing.expectEqualStrings(
        try arena.print("secret= explicit=passed-ok cwd={s}", .{expected_cwd}),
        result.text,
    );
}

test "parseAnnotations ignores absent and non-object annotations" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"name\":\"a\"}",
        "{\"name\":\"a\",\"annotations\":null}",
        "{\"name\":\"a\",\"annotations\":\"bad\"}",
        "{\"name\":\"a\",\"annotations\":{\"title\":123,\"readOnlyHint\":\"yes\"}}",
    }) |raw| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        const got = try Connection.parseAnnotations(arena, parsed);
        try testing.expectEqualDeep(tools.Annotations{}, got);
    }
}

test "Servers.init frees partial allocations across all tripwire failure points" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    const specs = [_]Server{
        .{ .name = "s1", .transport = .{ .http = .{ .url = "https://example.test/mcp" } } },
        .{ .name = "s2", .transport = .{ .http = .{ .url = "https://example.test/mcp2" } } },
    };

    defer Servers.init_tw.reset();
    for (std.meta.tags(Servers.init_tw.FailPoint)) |point| {
        Servers.init_tw.errorAlways(point, error.OutOfMemory);
        try testing.expectError(
            error.OutOfMemory,
            Servers.init(testing.allocator, testing.io, &specs, &env, .{
                .auth_path = "/tmp/auth.json",
                .cwd = "/tmp/work",
            }),
        );
        try Servers.init_tw.end(.reset);
    }
}

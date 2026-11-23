//! Model Context Protocol servers as a source of tools. jig speaks to each
//! server over Streamable HTTP and uses only its tools. A tool of the server
//! `work` named `search` is the tool `work__search`.

const std = @import("std");
const config = @import("config.zig");
const tools = @import("tools.zig");
const registry = @import("registry.zig");
const sse = @import("providers/sse.zig");
const Abort = @import("abort.zig").Abort;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tool = tools.Tool;

const cancel_wait: Io.Duration = .fromSeconds(2);
const max_tool_pages: u32 = 100;

/// Encodes as `{}`, which an empty tuple does not.
const Empty = struct {};

/// The protocol version that jig asks for.
pub const protocol_version = "2025-11-25";

/// One server, as `jig.mcp` gives it.
pub const Server = struct {
    name: []const u8,
    /// Expanded as the url of a provider.
    url: []const u8,
    /// Sent with every request. A value is expanded as `url` is.
    headers: []const config.Header = &.{},
    /// The names of the tools to keep, as the server names them. Null keeps all.
    tools: ?[]const []const u8 = null,
};

/// The servers of a core and their tools. It must outlive every user of its
/// tools.
pub const Servers = struct {
    gpa: Allocator,
    io: Io,
    connections: []Connection,
    /// Guards the state of each connection.
    lock: Io.Mutex = .init,
    connecting: Io.Group = .init,
    notify: ?tools.Notify = null,

    /// Expands the urls and headers with `env`. A server whose url or
    /// headers name a variable that is not set gives a notice when it starts.
    pub fn init(gpa: Allocator, io: Io, servers: []const Server, env: *const std.process.Environ.Map) !*Servers {
        const self = try gpa.create(Servers);
        errdefer gpa.destroy(self);
        const connections = try gpa.alloc(Connection, servers.len);
        self.* = .{ .gpa = gpa, .io = io, .connections = connections };
        var made: usize = 0;
        errdefer {
            for (connections[0..made]) |*connection| connection.deinit();
            gpa.free(connections);
        }
        for (servers, connections) |server, *connection| {
            try connection.init(self, server, env);
            made += 1;
        }
        return self;
    }

    /// Connects to each server in the background. `notify` hears why a
    /// server cannot be used.
    pub fn start(self: *Servers, notify: ?tools.Notify) void {
        self.notify = notify;
        for (self.connections) |*connection| {
            self.connecting.concurrent(self.io, Connection.connect, .{connection}) catch {
                connection.fail("cannot start a task");
            };
        }
    }

    /// Stops the servers that still connect. They tell no one after this.
    pub fn stop(self: *Servers) void {
        self.connecting.cancel(self.io);
        self.notify = null;
    }

    pub fn deinit(self: *Servers) void {
        self.stop();
        for (self.connections) |*connection| connection.deinit();
        self.gpa.free(self.connections);
        self.gpa.destroy(self);
    }

    /// The tools of the servers, for a registry.
    pub fn dynamic(self: *Servers) registry.Dynamic {
        return .{ .ctx = self, .list = list, .settle = settle };
    }

    fn list(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const *const Tool {
        const self: *Servers = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var found: std.ArrayList(*const Tool) = .empty;
        for (self.connections) |*connection| {
            if (connection.state != .ready) continue;
            for (connection.tools) |*tool| try found.append(arena, tool);
        }
        return found.items;
    }

    /// Waits until no server is still connecting, `timeout` is over, or
    /// `abort` is set.
    fn settle(ctx: *anyopaque, abort: *Abort, timeout: Io.Duration) void {
        const self: *Servers = @ptrCast(@alignCast(ctx));
        const deadline = Io.Clock.awake.now(self.io).addDuration(timeout);
        while (self.anyConnecting() and !abort.isSet()) {
            if (Io.Clock.awake.now(self.io).nanoseconds >= deadline.nanoseconds) return;
            Io.sleep(self.io, .fromMilliseconds(20), .awake) catch return;
        }
    }

    fn anyConnecting(self: *Servers) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.connections) |connection| {
            if (connection.state == .connecting) return true;
        }
        return false;
    }
};

const Connection = struct {
    owner: *Servers,
    /// Owns the expanded config, the session and the tools.
    arena_state: std.heap.ArenaAllocator,
    name: []const u8,
    uri: ?std.Uri,
    headers: []const std.http.Header,
    keep: ?[]const []const u8,
    /// Why the config cannot be used, before it connects.
    problem: ?[]const u8 = null,
    client: std.http.Client,
    /// Guarded by `Servers.lock`.
    state: enum { connecting, ready, failed } = .connecting,
    /// Guarded by `session_lock`; allocated on `owner.gpa`.
    session_lock: Io.Mutex = .init,
    session: ?[]const u8 = null,
    version: []const u8 = protocol_version,
    tools: []Tool = &.{},
    remotes: []Remote = &.{},
    next_id: std.atomic.Value(u64) = .init(1),

    fn init(self: *Connection, owner: *Servers, server: Server, env: *const std.process.Environ.Map) !void {
        self.* = .{
            .owner = owner,
            .arena_state = .init(owner.gpa),
            .name = undefined,
            .uri = null,
            .headers = &.{},
            .keep = server.tools,
            .client = .{ .allocator = owner.gpa, .io = owner.io },
        };
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        self.name = try arena.dupe(u8, server.name);
        if (server.tools) |names| {
            const kept = try arena.alloc([]const u8, names.len);
            for (kept, names) |*copy, name| copy.* = try arena.dupe(u8, name);
            self.keep = kept;
        }
        var missing: []const u8 = undefined;
        const url = config.expand(arena, server.url, env, &missing) catch |err| switch (err) {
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
        self.uri = std.Uri.parse(try arena.dupe(u8, valid_url)) catch {
            self.problem = "its url is not valid";
            return;
        };
        const headers = try arena.alloc(std.http.Header, server.headers.len);
        for (headers, server.headers) |*header, given| {
            if (!config.isToken(given.name)) {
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
            if (!config.isValue(value)) {
                self.problem = try arena.print("the value of its header {s} is not valid", .{given.name});
                return;
            }
            header.* = .{ .name = try arena.dupe(u8, given.name), .value = try arena.dupe(u8, value) };
        }
        self.headers = headers;
    }

    fn deinit(self: *Connection) void {
        if (self.session) |session| self.owner.gpa.free(session);
        self.client.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn fail(self: *Connection, why: []const u8) void {
        if (self.owner.notify) |notify| {
            var buffer: [512]u8 = undefined;
            const text = std.mem.print(
                &buffer,
                "the MCP server {s} cannot be used: {s}",
                .{ self.name, why },
            ) catch "an MCP server cannot be used";
            notify.send(notify.ctx, .err, text);
        }
        self.owner.lock.lockUncancelable(self.owner.io);
        defer self.owner.lock.unlock(self.owner.io);
        self.state = .failed;
    }

    fn connect(self: *Connection) void {
        if (self.problem) |why| return self.fail(why);
        var diagnostics: Diagnostics = .{};
        self.handshake(&diagnostics) catch |err| switch (err) {
            error.Canceled => return,
            else => return self.fail(if (diagnostics.len > 0) diagnostics.message() else @errorName(err)),
        };
        self.owner.lock.lockUncancelable(self.owner.io);
        defer self.owner.lock.unlock(self.owner.io);
        self.state = .ready;
    }

    fn handshake(self: *Connection, diagnostics: *Diagnostics) !void {
        const arena = self.arena_state.allocator();
        var scratch_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const started = try self.rpc(scratch, "initialize", .{
            .protocolVersion = protocol_version,
            .capabilities = Empty{},
            .clientInfo = .{ .name = "jig", .version = "0" },
        }, null, diagnostics);
        if (started.object.get("protocolVersion")) |version| if (version == .string) {
            self.version = try arena.dupe(u8, version.string);
        };
        try self.notifyServer(scratch, "notifications/initialized", diagnostics);

        var found: std.ArrayList(Tool) = .empty;
        var remotes: std.ArrayList(Remote) = .empty;
        var cursor: ?[]const u8 = null;
        var pages: u32 = 0;
        while (pages < max_tool_pages) : (pages += 1) {
            const page = if (cursor) |next|
                try self.rpc(scratch, "tools/list", .{ .cursor = next }, null, diagnostics)
            else
                try self.rpc(scratch, "tools/list", Empty{}, null, diagnostics);
            const listed = page.object.get("tools") orelse return diagnostics.fail("tools/list gave no tools", .{});
            if (listed != .array) return diagnostics.fail("tools/list gave no list of tools", .{});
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
        for (self.tools, self.remotes) |*tool, *remote| tool.ctx = remote;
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
        return .{
            .tool = .{
                .name = try toolName(arena, self.name, name.string),
                .description = try arena.dupe(u8, description),
                .parameters_json = try std.json.Stringify.valueAlloc(arena, schema, .{}),
                .execute = call,
            },
            .remote = .{ .connection = self, .name = try arena.dupe(u8, name.string) },
        };
    }

    fn rpc(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        params: anytype,
        abort: ?*Abort,
        diagnostics: *Diagnostics,
    ) !std.json.Value {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const body = try std.json.Stringify.valueAlloc(
            arena,
            .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params },
            .{},
        );
        const message = if (abort) |set|
            self.postAbortable(arena, body, id, set, null, diagnostics) catch |err| {
                if (err == error.Aborted) self.cancelRequest(arena, id);
                return err;
            }
        else
            try self.post(arena, body, id, diagnostics);
        const reply = message orelse return diagnostics.fail("{s}: the server sent no response", .{method});
        if (reply.object.get("error")) |failure| {
            const text = if (failure == .object)
                if (failure.object.get("message")) |found|
                    if (found == .string) found.string else ""
                else
                    ""
            else
                "";
            return diagnostics.fail(
                "{s}: {s}",
                .{ method, if (text.len > 0) text else "the server gave an error" },
            );
        }
        const result = reply.object.get("result") orelse
            return diagnostics.fail("{s}: the response has no result", .{method});
        if (result != .object) return diagnostics.fail("{s}: the result is not an object", .{method});
        return result;
    }

    fn notifyServer(self: *Connection, arena: Allocator, method: []const u8, diagnostics: *Diagnostics) !void {
        const body = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .method = method }, .{});
        _ = try self.post(arena, body, null, diagnostics);
    }

    fn cancelRequest(self: *Connection, arena: Allocator, id: u64) void {
        const body = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .method = "notifications/cancelled",
            .params = .{ .requestId = id, .reason = "the user interrupted" },
        }, .{}) catch return;
        var diagnostics: Diagnostics = .{};
        var never: Abort = .{};
        _ = self.postAbortable(arena, body, null, &never, cancel_wait, &diagnostics) catch |err| switch (err) {
            else => {},
        };
    }

    fn postAbortable(
        self: *Connection,
        arena: Allocator,
        body: []const u8,
        id: ?u64,
        abort: *Abort,
        timeout: ?Io.Duration,
        diagnostics: *Diagnostics,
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
        try select.concurrent(.stop, Abort.wait, .{ abort, self.owner.io, .none });
        if (timeout) |limit| try select.concurrent(.late, Io.sleep, .{ self.owner.io, limit, .awake });
        try select.concurrent(.reply, post, .{ self, arena, body, id, diagnostics });
        while (true) switch (try select.await()) {
            .reply => |result| return result,
            .stop => |set| if (set) return error.Aborted,
            .late => |result| {
                // Join `post` before touching `diagnostics` so it cannot race on the buffer.
                select.cancelDiscard();
                result catch return error.Canceled;
                return diagnostics.fail("the server did not answer in time", .{});
            },
        };
    }

    const PostError = error{ OutOfMemory, Http, Canceled };

    fn currentSession(self: *Connection, arena: Allocator) Allocator.Error!?[]const u8 {
        self.session_lock.lockUncancelable(self.owner.io);
        defer self.session_lock.unlock(self.owner.io);
        const session = self.session orelse return null;
        return try arena.dupe(u8, session);
    }

    fn updateSession(self: *Connection, value: []const u8) Allocator.Error!void {
        self.session_lock.lockUncancelable(self.owner.io);
        defer self.session_lock.unlock(self.owner.io);
        if (self.session) |existing| if (std.mem.eql(u8, existing, value)) return;
        const owned = try self.owner.gpa.dupe(u8, value);
        if (self.session) |existing| self.owner.gpa.free(existing);
        self.session = owned;
    }

    fn post(
        self: *Connection,
        arena: Allocator,
        body: []const u8,
        id: ?u64,
        diagnostics: *Diagnostics,
    ) PostError!?std.json.Value {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{ .name = "accept", .value = "application/json, text/event-stream" });
        try headers.append(arena, .{ .name = "mcp-protocol-version", .value = self.version });
        if (try self.currentSession(arena)) |session| {
            try headers.append(arena, .{ .name = "mcp-session-id", .value = session });
        }
        try headers.appendSlice(arena, self.headers);

        var req = self.client.request(.POST, self.uri.?, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers.items,
        }) catch |err| return httpFail(null, diagnostics, err);
        defer req.deinit();
        req.sendBodyComplete(@constCast(body)) catch |err| return httpFail(req.connection, diagnostics, err);
        var response = req.receiveHead(&.{}) catch |err| return httpFail(req.connection, diagnostics, err);

        var it = response.head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                try self.updateSession(header.value);
            }
        }
        const status = response.head.status;
        const streams = if (response.head.content_type) |kind|
            std.ascii.startsWithIgnoreCase(kind, "text/event-stream")
        else
            false;
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        if (status.class() != .success) {
            const text = reader.allocRemaining(arena, .limited(16 * 1024)) catch "";
            diagnostics.print("HTTP {d}: {s}", .{
                @backingInt(status),
                std.mem.trim(u8, text, &std.ascii.whitespace),
            });
            return error.Http;
        }
        const wanted = id orelse return null;
        if (!streams) {
            const text = reader.allocRemaining(arena, .limited(64 * 1024 * 1024)) catch |err| {
                return httpFail(req.connection, diagnostics, err);
            };
            return try responseTo(arena, text, wanted);
        }
        var events: sse.Events = .{};
        defer events.deinit(self.owner.gpa);
        while (events.next(self.owner.gpa, reader) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return httpFail(req.connection, diagnostics, err),
        }) |data| {
            if (try responseTo(arena, data, wanted)) |found| return found;
        }
        return null;
    }

    fn httpFail(
        connection: ?*std.http.Client.Connection,
        diagnostics: *Diagnostics,
        err: anyerror,
    ) error{ Http, Canceled } {
        const cause: anyerror = if (connection) |conn| cause: {
            conn.closing = true;
            break :cause switch (err) {
                error.ReadFailed => conn.stream_reader.err orelse err,
                error.WriteFailed => conn.stream_writer.err orelse err,
                else => err,
            };
        } else err;
        if (cause == error.Canceled) return error.Canceled;
        diagnostics.print("{s}", .{@errorName(cause)});
        return error.Http;
    }

    /// The message in `text` when it is the response with the id `id`.
    fn responseTo(arena: Allocator, text: []const u8, id: u64) error{OutOfMemory}!?std.json.Value {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (value != .object) return null;
        const given = value.object.get("id") orelse return null;
        const matches = switch (given) {
            .integer => |number| number == id,
            .string => |string| std.fmt.parseInt(u64, string, 10) catch null == id,
            else => false,
        };
        return if (matches) value else null;
    }
};

/// The tool of a server that a jig tool stands for.
const Remote = struct {
    connection: *Connection,
    name: []const u8,
};

/// Formats an MCP tool name as `server__tool`, replacing disallowed characters
/// with `_` and truncating to 64 characters.
pub fn toolName(arena: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]const u8 {
    const name = try arena.print("{s}__{s}", .{ server, tool });
    for (name) |*byte| {
        if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '-') byte.* = '_';
    }
    return name[0..@min(name.len, 64)];
}

fn call(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const remote: *const Remote = @ptrCast(@alignCast(tool.ctx.?));
    const raw = if (args_json.len == 0) "{}" else args_json;
    const arguments = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch
        return tools.fail(arena, "the arguments are not JSON", .{});
    var diagnostics: Diagnostics = .{};
    const result = remote.connection.rpc(
        arena,
        "tools/call",
        .{ .name = remote.name, .arguments = arguments },
        ctx.abort,
        &diagnostics,
    ) catch |err| switch (err) {
        error.Aborted => return tools.plainResult(arena, "aborted by user", true),
        error.OutOfMemory => return tools.fail(arena, "out of memory", .{}),
        else => return tools.fail(
            arena,
            "{s}",
            .{if (diagnostics.len > 0) diagnostics.message() else @errorName(err)},
        ),
    };
    const failed = if (result.object.get("isError")) |flag| flag == .bool and flag.bool else false;
    const text = resultText(arena, result) catch return tools.fail(arena, "out of memory", .{});
    var output = tools.plainResult(arena, text, failed);
    if (result.object.get("structuredContent")) |structured| {
        output.details_json = std.json.Stringify.valueAlloc(arena, structured, .{}) catch "";
    }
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
    if (out.written().len == 0) if (result.object.get("structuredContent")) |structured| {
        std.json.Stringify.value(structured, .{}, &out.writer) catch return error.OutOfMemory;
    };
    return out.written();
}

/// Why a request failed. Text beyond the buffer is cut off.
const Diagnostics = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    fn message(self: *const Diagnostics) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var writer: Io.Writer = .fixed(&self.buffer);
        writer.print(fmt, args) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        self.len = writer.end;
    }

    fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{Http} {
        self.print(fmt, args);
        return error.Http;
    }
};

const testing = std.testing;

/// Local HTTP MCP server handling `initialize`, SSE `tools/list` and
/// `tools/call` while recording received requests.
const FakeServer = struct {
    server: Io.net.Server,
    task: Io.Future(void),
    clients: Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    lock: Io.Mutex = .init,
    /// One line for each request: its method, its session and its `x-team` header.
    seen: std.ArrayList(u8) = .empty,
    url_buffer: [64]u8 = undefined,
    repeat_cursor: bool = false,
    rotate_session: bool = false,
    session_seq: std.atomic.Value(u32) = .init(1),

    fn start(self: *FakeServer) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        self.* = .{
            .server = address.listen(testing.io, .{}) catch |err| switch (err) {
                error.Unexpected => return error.SkipZigTest,
                else => |e| return e,
            },
            .task = undefined,
        };
        self.task = try testing.io.concurrent(serve, .{self});
    }

    fn deinit(self: *FakeServer) void {
        self.stopped.store(true, .release);
        self.task.cancel(testing.io);
        self.clients.cancel(testing.io);
        self.server.deinit(testing.io);
        self.seen.deinit(testing.allocator);
        self.* = undefined;
    }

    fn url(self: *FakeServer) []const u8 {
        return std.mem.print(
            &self.url_buffer,
            "http://127.0.0.1:{d}/mcp",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
    }

    fn serve(self: *FakeServer) void {
        while (!self.stopped.load(.acquire)) {
            const connection = self.server.accept(testing.io) catch return;
            self.clients.concurrent(testing.io, handleClient, .{ self, connection }) catch {
                connection.close(testing.io);
            };
        }
    }

    fn handleClient(self: *FakeServer, connection: Io.net.Stream) void {
        defer connection.close(testing.io);
        self.answer(connection) catch |err| switch (err) {
            else => {},
        };
    }

    fn answer(self: *FakeServer, connection: Io.net.Stream) !void {
        var read_buffer: [8192]u8 = undefined;
        var write_buffer: [8192]u8 = undefined;
        var reader = connection.reader(testing.io, &read_buffer);
        var writer = connection.writer(testing.io, &write_buffer);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (!self.stopped.load(.acquire)) {
            var request = http.receiveHead() catch return;
            var session: []const u8 = "-";
            var team: []const u8 = "-";
            var session_buffer: [64]u8 = undefined;
            var team_buffer: [64]u8 = undefined;
            var it = request.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                    session = try copyInto(&session_buffer, header.value);
                }
                if (std.ascii.eqlIgnoreCase(header.name, "x-team")) {
                    team = try copyInto(&team_buffer, header.value);
                }
            }
            var body_buffer: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buffer);
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const body = try body_reader.allocRemaining(arena, .limited(1 << 20));
            const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const method = message.object.get("method").?.string;
            {
                self.lock.lockUncancelable(testing.io);
                defer self.lock.unlock(testing.io);
                try self.seen.print(testing.allocator, "{s} {s} {s}\n", .{ method, session, team });
            }
            const id = if (message.object.get("id")) |found| found.integer else {
                try request.respond("", .{ .status = .accepted });
                continue;
            };
            if (std.mem.eql(u8, method, "initialize")) {
                const init_body = try arena.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":\"2025-06-18\"," ++
                        "\"capabilities\":{{\"tools\":{{}}}}," ++
                        "\"serverInfo\":{{\"name\":\"fake\",\"version\":\"1\"}}}}}}",
                    .{id},
                );
                try request.respond(init_body, .{ .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "mcp-session-id", .value = "s-1" },
                } });
            } else if (std.mem.eql(u8, method, "tools/list")) {
                const page = if (self.repeat_cursor)
                    "{\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}],\"nextCursor\":\"loop\"}"
                else if (message.object.get("params").?.object.get("cursor") == null)
                    "{\"tools\":[{\"name\":\"search\",\"description\":\"Finds things.\"," ++
                        "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}]," ++
                        "\"nextCursor\":\"2\"}"
                else
                    "{\"tools\":[{\"name\":\"drop.all\",\"inputSchema\":{\"type\":\"object\"}}," ++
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
                    try Io.sleep(testing.io, .fromSeconds(10), .awake);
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
                const call_body = try arena.print(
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

    fn copyInto(buffer: []u8, text: []const u8) ![]const u8 {
        if (text.len > buffer.len) return error.NoSpaceLeft;
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }

    fn requests(self: *FakeServer) []const u8 {
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        return self.seen.items;
    }
};

const Heard = struct {
    lock: Io.Mutex = .init,
    texts: std.ArrayList([]const u8) = .empty,

    fn notify(self: *Heard) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, _: tools.Notify.Level, text: []const u8) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        const duped = testing.allocator.dupe(u8, text) catch return;
        self.texts.append(testing.allocator, duped) catch {
            testing.allocator.free(duped);
            return;
        };
    }

    fn deinit(self: *Heard) void {
        for (self.texts.items) |text| testing.allocator.free(text);
        self.texts.deinit(testing.allocator);
        self.* = undefined;
    }
};

fn settled(servers: *Servers) void {
    var abort: Abort = .{};
    servers.dynamic().settle(servers, &abort, .fromSeconds(10));
}

test "MCP handshake discovers prefixed tools and executes tool calls" {
    var fake: FakeServer = undefined;
    try fake.start();
    defer fake.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TEAM", "core");
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{
        .name = "work",
        .url = fake.url(),
        .headers = &.{.{ .name = "x-team", .value = "${TEAM}" }},
        .tools = &.{ "search", "drop.all" },
    }}, &env);
    defer servers.deinit();
    var heard: Heard = .{};
    defer heard.deinit();
    servers.start(heard.notify());
    settled(servers);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("work__search", listed[0].name);
    try testing.expectEqualStrings("Finds things.", listed[0].description);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}",
        listed[0].parameters_json,
    );
    try testing.expectEqualStrings("work__drop_all", listed[1].name);

    var abort: Abort = .{};
    const context: tools.Context = .{ .io = testing.io, .environ = .empty, .abort = &abort };
    const found = listed[0].execute(listed[0], context, arena, "{\"q\":\"cats\"}");
    try testing.expect(!found.is_error);
    try testing.expectEqualStrings("found cats\n[image left out]", found.text);
    try testing.expectEqualStrings("{\"q\":\"cats\"}", found.details_json);
    try testing.expect(listed[0].execute(listed[0], context, arena, "{\"q\":\"bad\"}").is_error);

    try testing.expectEqualStrings(
        \\initialize - core
        \\notifications/initialized s-1 core
        \\tools/list s-1 core
        \\tools/list s-1 core
        \\tools/call s-1 core
        \\tools/call s-1 core
        \\
    , fake.requests());
    try testing.expectEqual(0, heard.texts.items.len);
}

test "an interrupt ends a call that waits for its server" {
    var fake: FakeServer = undefined;
    try fake.start();
    defer fake.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{ .name = "work", .url = fake.url() }}, &env);
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = (try servers.dynamic().list(servers, arena))[0];

    var abort: Abort = .{};
    const Interrupt = struct {
        fn after(set: *Abort) void {
            Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch return;
            set.set(testing.io);
        }
    };
    var interrupting = try testing.io.concurrent(Interrupt.after, .{&abort});
    defer interrupting.cancel(testing.io);
    const result = tool.execute(
        tool,
        .{ .io = testing.io, .environ = .empty, .abort = &abort },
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
        .{ .name = "gone", .url = "http://127.0.0.1:1/mcp" },
        .{
            .name = "secret",
            .url = "http://127.0.0.1:1/mcp",
            .headers = &.{.{ .name = "authorization", .value = "Bearer ${NOPE_TOKEN}" }},
        },
    }, &env);
    defer servers.deinit();
    var heard: Heard = .{};
    defer heard.deinit();
    servers.start(heard.notify());
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(0, (try servers.dynamic().list(servers, arena_state.allocator())).len);
    try testing.expectEqual(2, heard.texts.items.len);
    const both = try std.mem.join(testing.allocator, "|", heard.texts.items);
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
        .{ .name = "scheme", .url = "ftp://example.com/mcp" },
        .{ .name = "empty_hdr", .url = "http://127.0.0.1:1/mcp", .headers = &.{.{ .name = "", .value = "x" }} },
        .{
            .name = "crlf_hdr",
            .url = "http://127.0.0.1:1/mcp",
            .headers = &.{.{ .name = "authorization", .value = "Bearer ${BAD_SECRET}" }},
        },
    }, &env);
    defer servers.deinit();
    var heard: Heard = .{};
    defer heard.deinit();
    servers.start(heard.notify());
    settled(servers);

    try testing.expectEqual(3, heard.texts.items.len);
    for (heard.texts.items) |notice| {
        try testing.expect(std.mem.find(u8, notice, "top") == null);
        try testing.expect(std.mem.find(u8, notice, "secret") == null);
    }
    const all = try std.mem.join(testing.allocator, "|", heard.texts.items);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.find(u8, all, "the MCP server scheme cannot be used: its url is not valid") != null);
    const bad_name = "the MCP server empty_hdr cannot be used: a header name is not valid";
    const bad_val = "the MCP server crlf_hdr cannot be used: the value of its header authorization is not valid";
    try testing.expect(std.mem.find(u8, all, bad_name) != null);
    try testing.expect(std.mem.find(u8, all, bad_val) != null);
}

test "MCP tools/list stops on repeated nextCursor" {
    var fake: FakeServer = undefined;
    try fake.start();
    defer fake.deinit();
    fake.repeat_cursor = true;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{ .name = "work", .url = fake.url() }}, &env);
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
    try fake.start();
    defer fake.deinit();
    fake.rotate_session = true;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(testing.allocator, testing.io, &.{.{ .name = "work", .url = fake.url() }}, &env);
    defer servers.deinit();
    servers.start(null);
    settled(servers);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tool = (try servers.dynamic().list(servers, arena_state.allocator()))[0];

    const Runner = struct {
        fn run(t: *const Tool) void {
            var local_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer local_arena.deinit();
            var abort: Abort = .{};
            const ctx: tools.Context = .{ .io = testing.io, .environ = .empty, .abort = &abort };
            const res = t.execute(t, ctx, local_arena.allocator(), "{\"q\":\"ok\"}");
            std.debug.assert(!res.is_error);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(testing.io);
    for (0..6) |_| group.concurrent(testing.io, Runner.run, .{tool}) catch Runner.run(tool);
    try group.await(testing.io);
}

test "MCP toolName sanitizes unsupported characters and caps length at 64" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("my_server__a_b_c", try toolName(arena, "my server", "a.b/c"));
    const long: [100]u8 = @splat('x');
    try testing.expectEqual(64, (try toolName(arena, "s", &long)).len);
}

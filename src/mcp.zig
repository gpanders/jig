//! Model Context Protocol servers as a source of tools. jig speaks to each
//! server over Streamable HTTP and uses only its tools. A tool of the server
//! `work` named `search` is the tool `work__search`.

const std = @import("std");
const auth = @import("auth.zig");
const config = @import("config.zig");
const oauth = @import("oauth.zig");
const tools = @import("tools.zig");
const registry = @import("registry.zig");
const sse = @import("providers/sse.zig");
const Abort = @import("abort.zig").Abort;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tool = tools.Tool;

const cancel_wait: Io.Duration = .fromSeconds(2);
const max_tool_pages: u32 = 100;
const refresh_skew_ms: i64 = 60_000;

/// Encodes as `{}`, which an empty tuple does not.
const Empty = struct {};

/// The protocol version that jig asks for.
pub const protocol_version = "2025-11-25";

pub const OAuthConfig = oauth.ClientConfig;

/// One server, as `jig.mcp` gives it.
pub const Server = struct {
    name: []const u8,
    /// Expanded as the url of a provider.
    url: []const u8,
    /// Sent with every request. A value is expanded as `url` is.
    headers: []const config.Header = &.{},
    /// The names of the tools to keep, as the server names them. Null keeps all.
    tools: ?[]const []const u8 = null,
    oauth: OAuthConfig = .{},
};

/// The servers of a core and their tools. It must outlive every user of its
/// tools.
pub const Servers = struct {
    gpa: Allocator,
    io: Io,
    connections: []Connection,
    auth_path: ?[]const u8 = null,
    login_timeout: Io.Duration = .fromSeconds(300),
    /// Guards the state of each connection.
    lock: Io.Mutex = .init,
    /// Serializes interactive OAuth login flows so only one prompts at a time.
    auth_lock: Io.Mutex = .init,
    connecting: Io.Group = .init,
    notify: ?tools.Notify = null,

    pub const Options = struct {
        auth_path: ?[]const u8 = null,
        login_timeout: Io.Duration = .fromSeconds(300),
    };

    /// Expands the urls and headers with `env`. A server whose url or
    /// headers name a variable that is not set gives a notice when it starts.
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
        self.* = .{
            .gpa = gpa,
            .io = io,
            .connections = connections,
            .auth_path = if (options.auth_path) |p| try gpa.dupe(u8, p) else null,
            .login_timeout = options.login_timeout,
        };
        errdefer if (self.auth_path) |p| gpa.free(p);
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

    /// Stops background connect and auth tasks. They emit no notices after this.
    pub fn stop(self: *Servers) void {
        self.connecting.cancel(self.io);
        self.notify = null;
    }

    pub fn deinit(self: *Servers) void {
        self.stop();
        for (self.connections) |*connection| connection.deinit();
        self.gpa.free(self.connections);
        if (self.auth_path) |p| self.gpa.free(p);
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

const OwnedToken = struct {
    access: []const u8,
    refresh: ?[]const u8 = null,
    expires: ?i64 = null,
    issuer: ?[]const u8 = null,
    resource: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    token_auth_method: ?[]const u8 = null,
    scope: ?[]const u8 = null,

    fn fromStored(gpa: Allocator, stored: auth.Stored) Allocator.Error!?OwnedToken {
        if (stored.type != .oauth) return null;
        const raw_access = stored.access orelse return null;
        var out: OwnedToken = .{ .access = try gpa.dupe(u8, raw_access), .expires = stored.expires };
        errdefer out.deinit(gpa);
        if (stored.refresh) |v| out.refresh = try gpa.dupe(u8, v);
        if (stored.issuer) |v| out.issuer = try gpa.dupe(u8, v);
        if (stored.resource) |v| out.resource = try gpa.dupe(u8, v);
        if (stored.token_endpoint) |v| out.token_endpoint = try gpa.dupe(u8, v);
        if (stored.client_id) |v| out.client_id = try gpa.dupe(u8, v);
        if (stored.client_secret) |v| out.client_secret = try gpa.dupe(u8, v);
        if (stored.token_auth_method) |v| out.token_auth_method = try gpa.dupe(u8, v);
        if (stored.scope) |v| out.scope = try gpa.dupe(u8, v);
        return out;
    }

    fn toStored(self: OwnedToken) auth.Stored {
        return .{
            .type = .oauth,
            .access = self.access,
            .refresh = self.refresh,
            .expires = self.expires,
            .issuer = self.issuer,
            .resource = self.resource,
            .token_endpoint = self.token_endpoint,
            .client_id = self.client_id,
            .client_secret = self.client_secret,
            .token_auth_method = self.token_auth_method,
            .scope = self.scope,
        };
    }

    fn deinit(self: *OwnedToken, gpa: Allocator) void {
        gpa.free(self.access);
        if (self.refresh) |v| gpa.free(v);
        if (self.issuer) |v| gpa.free(v);
        if (self.resource) |v| gpa.free(v);
        if (self.token_endpoint) |v| gpa.free(v);
        if (self.client_id) |v| gpa.free(v);
        if (self.client_secret) |v| gpa.free(v);
        if (self.token_auth_method) |v| gpa.free(v);
        if (self.scope) |v| gpa.free(v);
        self.* = undefined;
    }
};

const Connection = struct {
    owner: *Servers,
    /// Owns the expanded config, the session and the tools.
    arena_state: std.heap.ArenaAllocator,
    name: []const u8,
    url: ?[]const u8 = null,
    resource_key: ?[]const u8 = null,
    uri: ?std.Uri,
    headers: []const std.http.Header,
    has_static_auth: bool = false,
    oauth_cfg: OAuthConfig = .{},
    keep: ?[]const []const u8,
    /// Why the config cannot be used, before it connects.
    problem: ?[]const u8 = null,
    client: std.http.Client,
    /// Guarded by `Servers.lock`.
    state: enum { connecting, authorizing, ready, failed } = .connecting,
    /// Guarded by `session_lock`; allocated on `owner.gpa`.
    session_lock: Io.Mutex = .init,
    session: ?[]const u8 = null,
    /// Guarded by `token_lock`; allocated on `owner.gpa`.
    token_lock: Io.Mutex = .init,
    token: ?OwnedToken = null,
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
        const duped_url = try arena.dupe(u8, valid_url);
        self.url = duped_url;
        self.resource_key = oauth.canonicalResource(arena, duped_url) catch null;
        self.uri = std.Uri.parse(duped_url) catch {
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
            if (std.ascii.eqlIgnoreCase(given.name, "authorization")) self.has_static_auth = true;
            header.* = .{ .name = try arena.dupe(u8, given.name), .value = try arena.dupe(u8, value) };
        }
        self.headers = headers;

        var oauth_cfg: OAuthConfig = .{};
        if (server.oauth.client_id) |id| oauth_cfg.client_id = try arena.dupe(u8, id);
        if (server.oauth.client_secret) |raw_secret| {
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
        if (server.oauth.scopes.len > 0) {
            const scopes = try arena.alloc([]const u8, server.oauth.scopes.len);
            for (scopes, server.oauth.scopes) |*slot, sc| slot.* = try arena.dupe(u8, sc);
            oauth_cfg.scopes = scopes;
        }
        self.oauth_cfg = oauth_cfg;
    }

    fn deinit(self: *Connection) void {
        if (self.session) |session| self.owner.gpa.free(session);
        if (self.token) |*tok| tok.deinit(self.owner.gpa);
        self.client.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn notifyInfo(self: *Connection, comptime fmt: []const u8, args: anytype) void {
        const notify = self.owner.notify orelse return;
        var buffer: [2048]u8 = undefined;
        const text = std.mem.print(&buffer, fmt, args) catch return;
        notify.send(notify.ctx, .info, text);
    }

    fn notifyErr(self: *Connection, comptime fmt: []const u8, args: anytype) void {
        const notify = self.owner.notify orelse return;
        var buffer: [1024]u8 = undefined;
        const text = std.mem.print(&buffer, fmt, args) catch "an MCP server error occurred";
        notify.send(notify.ctx, .err, text);
    }

    fn fail(self: *Connection, why: []const u8) void {
        self.notifyErr("the MCP server {s} cannot be used: {s}", .{ self.name, why });
        self.owner.lock.lockUncancelable(self.owner.io);
        defer self.owner.lock.unlock(self.owner.io);
        self.state = .failed;
    }

    fn connect(self: *Connection) void {
        if (self.problem) |why| return self.fail(why);
        if (!self.has_static_auth) self.loadStoredToken();
        var diagnostics: Diagnostics = .{};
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
        self.owner.lock.lockUncancelable(self.owner.io);
        defer self.owner.lock.unlock(self.owner.io);
        self.state = .ready;
    }

    fn loadStoredToken(self: *Connection) void {
        const auth_path = self.owner.auth_path orelse return;
        const key = self.resource_key orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer arena_state.deinit();
        const store = auth.load(self.owner.io, arena_state.allocator(), auth_path) catch return;
        const stored = store.map.get(key) orelse return;
        const owned = OwnedToken.fromStored(self.owner.gpa, stored) catch return orelse return;
        self.token_lock.lockUncancelable(self.owner.io);
        defer self.token_lock.unlock(self.owner.io);
        if (self.token) |*old| old.deinit(self.owner.gpa);
        self.token = owned;
    }

    fn authorizeAndConnect(self: *Connection, challenge: ?oauth.Challenge) void {
        // Move out of `.connecting` immediately so `settle()` does not block chat
        // while waiting for the user to click the login URL.
        {
            self.owner.lock.lockUncancelable(self.owner.io);
            defer self.owner.lock.unlock(self.owner.io);
            self.state = .authorizing;
        }
        var oauth_diag: oauth.Diagnostics = .{};
        self.runInteractiveLogin(challenge, &oauth_diag) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => return self.fail("login timed out; run `jig auth login mcp:<server>`"),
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
        {
            self.owner.lock.lockUncancelable(self.owner.io);
            defer self.owner.lock.unlock(self.owner.io);
            self.state = .ready;
        }
        self.notifyInfo("MCP server {s} connected", .{self.name});
    }

    fn reauthorize(self: *Connection) void {
        var oauth_diag: oauth.Diagnostics = .{};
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
        {
            self.owner.lock.lockUncancelable(self.owner.io);
            defer self.owner.lock.unlock(self.owner.io);
            self.state = .ready;
        }
        self.notifyInfo("MCP server {s} reconnected", .{self.name});
    }

    fn runInteractiveLogin(
        self: *Connection,
        challenge: ?oauth.Challenge,
        diagnostics: *oauth.Diagnostics,
    ) oauth.Error!void {
        const url = self.url orelse return diagnostics.fail("missing server URL", .{});
        self.owner.auth_lock.lockUncancelable(self.owner.io);
        defer self.owner.auth_lock.unlock(self.owner.io);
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
        self.notifyInfo("MCP server {s} requires login: {s}", .{ self.name, flow.authorization_url });
        var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch.deinit();
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        const stored = try flow.waitAndExchange(
            scratch.allocator(),
            now_ms,
            self.owner.login_timeout,
            diagnostics,
        );
        const owned = try OwnedToken.fromStored(self.owner.gpa, stored) orelse
            return diagnostics.fail("token response missing access token", .{});
        {
            self.token_lock.lockUncancelable(self.owner.io);
            defer self.token_lock.unlock(self.owner.io);
            if (self.token) |*old| old.deinit(self.owner.gpa);
            self.token = owned;
        }
        if (self.owner.auth_path) |path| if (self.resource_key) |key| {
            auth.saveEntry(self.owner.gpa, self.owner.io, path, key, stored) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => self.notifyErr("MCP server {s}: could not save credentials to {s}", .{ self.name, path }),
            };
        };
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

        const started = try self.rpcInner(scratch, "initialize", .{
            .protocolVersion = protocol_version,
            .capabilities = Empty{},
            .clientInfo = .{ .name = "jig", .version = "0" },
        }, null, diagnostics, false, challenge_arena, challenge_out);
        if (started.object.get("protocolVersion")) |version| if (version == .string) {
            self.version = try arena.dupe(u8, version.string);
        };
        try self.notifyServer(scratch, "notifications/initialized", diagnostics, challenge_arena, challenge_out);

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
                    null,
                    diagnostics,
                    false,
                    challenge_arena,
                    challenge_out,
                )
            else
                try self.rpcInner(
                    scratch,
                    "tools/list",
                    Empty{},
                    null,
                    diagnostics,
                    false,
                    challenge_arena,
                    challenge_out,
                );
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
        var challenge: ?oauth.Challenge = null;
        return self.rpcInner(arena, method, params, abort, diagnostics, true, arena, &challenge);
    }

    fn rpcInner(
        self: *Connection,
        arena: Allocator,
        method: []const u8,
        params: anytype,
        abort: ?*Abort,
        diagnostics: *Diagnostics,
        mid_session: bool,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !std.json.Value {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const body = try std.json.Stringify.valueAlloc(
            arena,
            .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params },
            .{},
        );
        const message = self.sendWithAuthRetry(
            arena,
            body,
            id,
            abort,
            diagnostics,
            mid_session,
            challenge_arena,
            challenge_out,
        ) catch |err| {
            if (err == error.Aborted) self.cancelRequest(arena, id);
            return err;
        };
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

    fn sendWithAuthRetry(
        self: *Connection,
        arena: Allocator,
        body: []const u8,
        id: ?u64,
        abort: ?*Abort,
        diagnostics: *Diagnostics,
        mid_session: bool,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) !?std.json.Value {
        var attempt: u2 = 0;
        while (attempt < 2) : (attempt += 1) {
            const sent_token = try self.currentBearer(arena);
            const result = if (abort) |set|
                self.postAbortable(arena, body, id, set, null, sent_token, diagnostics, challenge_arena, challenge_out)
            else
                self.post(arena, body, id, sent_token, diagnostics, challenge_arena, challenge_out);
            return result catch |err| switch (err) {
                error.Unauthorized => {
                    if (attempt == 0 and !self.has_static_auth) {
                        if (try self.refreshAfter401(sent_token)) continue;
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
            self.owner.lock.lockUncancelable(self.owner.io);
            defer self.owner.lock.unlock(self.owner.io);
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
        _ = try self.sendWithAuthRetry(arena, body, null, null, diagnostics, false, challenge_arena, challenge_out);
    }

    fn cancelRequest(self: *Connection, arena: Allocator, id: u64) void {
        const body = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .method = "notifications/cancelled",
            .params = .{ .requestId = id, .reason = "the user interrupted" },
        }, .{}) catch return;
        var diagnostics: Diagnostics = .{};
        var never: Abort = .{};
        var ignored: ?oauth.Challenge = null;
        const tok = self.currentBearer(arena) catch null;
        _ = self.postAbortable(
            arena,
            body,
            null,
            &never,
            cancel_wait,
            tok,
            &diagnostics,
            arena,
            &ignored,
        ) catch |err| switch (err) {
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
        try select.concurrent(.stop, Abort.wait, .{ abort, self.owner.io, .none });
        if (timeout) |limit| try select.concurrent(.late, Io.sleep, .{ self.owner.io, limit, .awake });
        try select.concurrent(
            .reply,
            post,
            .{ self, arena, body, id, bearer, diagnostics, challenge_arena, challenge_out },
        );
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

    const PostError = error{ OutOfMemory, Http, Unauthorized, Canceled };

    fn currentBearer(self: *Connection, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.has_static_auth) return null;
        self.token_lock.lockUncancelable(self.owner.io);
        defer self.token_lock.unlock(self.owner.io);
        const tok = self.token orelse return null;
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        if (tok.expires) |exp| if (exp -| refresh_skew_ms <= now_ms and tok.refresh != null) {
            _ = self.refreshLocked() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        };
        const active = self.token orelse return null;
        return try arena.print("Bearer {s}", .{active.access});
    }

    fn refreshAfter401(self: *Connection, sent_bearer: ?[]const u8) Allocator.Error!bool {
        self.token_lock.lockUncancelable(self.owner.io);
        defer self.token_lock.unlock(self.owner.io);
        const tok = self.token orelse return false;
        if (sent_bearer) |sent| {
            if (std.mem.startsWith(u8, sent, "Bearer ") and !std.mem.eql(u8, sent["Bearer ".len..], tok.access)) {
                // Another concurrent request already refreshed the token.
                return true;
            }
        }
        if (tok.refresh == null) return false;
        return self.refreshLocked() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
    }

    fn refreshLocked(self: *Connection) oauth.Error!bool {
        const tok = self.token orelse return false;
        var scratch: std.heap.ArenaAllocator = .init(self.owner.gpa);
        defer scratch.deinit();
        var diag: oauth.Diagnostics = .{};
        const now_ms: i64 = @intCast(Io.Clock.real.now(self.owner.io).toMilliseconds());
        const updated = try oauth.refresh(scratch.allocator(), &self.client, tok.toStored(), now_ms, &diag);
        const owned = try OwnedToken.fromStored(self.owner.gpa, updated) orelse return false;
        if (self.token) |*old| old.deinit(self.owner.gpa);
        self.token = owned;
        if (self.owner.auth_path) |path| if (self.resource_key) |key| {
            auth.saveEntry(self.owner.gpa, self.owner.io, path, key, updated) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        };
        return true;
    }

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
        bearer: ?[]const u8,
        diagnostics: *Diagnostics,
        challenge_arena: Allocator,
        challenge_out: *?oauth.Challenge,
    ) PostError!?std.json.Value {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{ .name = "accept", .value = "application/json, text/event-stream" });
        try headers.append(arena, .{ .name = "mcp-protocol-version", .value = self.version });
        if (try self.currentSession(arena)) |session| {
            try headers.append(arena, .{ .name = "mcp-session-id", .value = session });
        }
        if (bearer) |auth_val| {
            try headers.append(arena, .{ .name = "authorization", .value = auth_val });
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

        var www_auth: ?oauth.Challenge = null;
        var it = response.head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                try self.updateSession(header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) {
                if (www_auth == null) www_auth = try oauth.parseChallenge(challenge_arena, header.value);
            }
        }
        const status = response.head.status;
        const streams = if (response.head.content_type) |kind|
            std.ascii.startsWithIgnoreCase(kind, "text/event-stream")
        else
            false;
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        if (status == .unauthorized) {
            _ = reader.discardRemaining() catch |err| switch (err) {
                else => {},
            };
            challenge_out.* = www_auth;
            diagnostics.print("HTTP 401: authentication required", .{});
            return error.Unauthorized;
        }
        if (status == .forbidden) if (www_auth) |ch| if (ch.err) |code| {
            if (std.mem.eql(u8, code, "insufficient_scope")) {
                _ = reader.discardRemaining() catch |err| switch (err) {
                    else => {},
                };
                if (ch.scope) |sc| {
                    self.notifyErr(
                        "MCP server {s} requires additional scopes ({s}); run `jig auth login mcp:{s}`",
                        .{ self.name, sc, self.name },
                    );
                } else {
                    self.notifyErr(
                        "MCP server {s} requires additional scopes; run `jig auth login mcp:{s}`",
                        .{ self.name, self.name },
                    );
                }
                return diagnostics.fail("HTTP 403: insufficient_scope", .{});
            }
        };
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
    required_token: ?[]const u8 = null,
    reject_refresh: bool = false,
    base_buf: [64]u8 = undefined,

    fn baseUrl(self: *FakeServer) []const u8 {
        return std.mem.print(
            &self.base_buf,
            "http://127.0.0.1:{d}",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
    }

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
            var auth_hdr: []const u8 = "";
            var session_buffer: [64]u8 = undefined;
            var team_buffer: [64]u8 = undefined;
            var auth_buffer: [128]u8 = undefined;
            var it = request.iterateHeaders();
            while (it.next()) |header| {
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
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const target = request.head.target;
            if (!std.mem.eql(u8, target, "/mcp")) {
                try self.answerOAuth(arena, &request, target);
                continue;
            }
            const wanted_tok = blk: {
                self.lock.lockUncancelable(testing.io);
                defer self.lock.unlock(testing.io);
                break :blk self.required_token;
            };
            if (wanted_tok) |tok| {
                const expected = try arena.print("Bearer {s}", .{tok});
                if (!std.mem.eql(u8, auth_hdr, expected)) {
                    var body_buf: [1024]u8 = undefined;
                    _ = request.readerExpectNone(&body_buf).discardRemaining() catch |err| switch (err) {
                        else => {},
                    };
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
                const reject = blk: {
                    self.lock.lockUncancelable(testing.io);
                    defer self.lock.unlock(testing.io);
                    break :blk self.reject_refresh;
                };
                if (reject) {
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

    fn requests(self: *FakeServer) []const u8 {
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        return self.seen.items;
    }
};

const Heard = struct {
    lock: Io.Mutex = .init,
    texts: std.ArrayList([]const u8) = .empty,
    changed: Io.Condition = .init,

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
        self.changed.broadcast(testing.io);
    }

    fn waitForSubstring(self: *Heard, needle: []const u8, start_index: usize) ![]const u8 {
        const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        while (true) {
            for (self.texts.items[start_index..]) |item| {
                if (std.mem.find(u8, item, needle) != null) return item;
            }
            const now = Io.Clock.awake.now(testing.io);
            if (now.nanoseconds >= deadline.nanoseconds) return error.Timeout;
            const rem = Io.Duration.fromNanoseconds(deadline.nanoseconds - now.nanoseconds);
            self.changed.waitTimeout(
                testing.io,
                &self.lock,
                .{ .duration = .{ .raw = rem, .clock = .awake } },
            ) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
        }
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
    }}, &env, .{});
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
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .url = fake.url() }},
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
    }, &env, .{});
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
    }, &env, .{});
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
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .url = fake.url() }},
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
    try fake.start();
    defer fake.deinit();
    fake.rotate_session = true;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const servers = try Servers.init(
        testing.allocator,
        testing.io,
        &.{.{ .name = "work", .url = fake.url() }},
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

fn hitCallbackUrl(url: []const u8) !void {
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{ .redirect_behavior = .unhandled });
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead(&.{});
    var buf: [1024]u8 = undefined;
    _ = try resp.reader(&buf).discardRemaining();
}

test "MCP OAuth in-session login, silent 401 refresh, and disconnect re-auth notice" {
    var fake: FakeServer = undefined;
    try fake.start();
    defer fake.deinit();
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
        &.{.{ .name = "work", .url = fake.url() }},
        &env,
        .{ .auth_path = auth_path, .login_timeout = .fromSeconds(5) },
    );
    defer servers.deinit();
    var heard: Heard = .{};
    defer heard.deinit();
    servers.start(heard.notify());

    // Settle must not block while interactive OAuth login is waiting on the user.
    settled(servers);
    const login_notice = try heard.waitForSubstring("MCP server work requires login: ", 0);
    const url_start = std.mem.find(u8, login_notice, "http://").?;
    const auth_url = login_notice[url_start..];
    const redir = try extractQueryParam(arena, auth_url, "redirect_uri");
    const state = try extractQueryParam(arena, auth_url, "state");
    const cb_url = try arena.print("{s}?code=ok&state={s}&iss={s}", .{ redir, state, fake.baseUrl() });
    try hitCallbackUrl(cb_url);

    _ = try heard.waitForSubstring("MCP server work connected", 0);
    const listed = try servers.dynamic().list(servers, arena);
    try testing.expectEqual(3, listed.len);

    // Verify token persisted to auth.json under canonical resource URL.
    const saved = try auth.load(testing.io, arena, auth_path);
    try testing.expectEqualStrings("acc-1", saved.map.get(fake.url()).?.access.?);

    // Rotate required token on server to trigger silent 401 refresh + single retry.
    {
        fake.lock.lockUncancelable(testing.io);
        fake.required_token = "acc-2";
        fake.lock.unlock(testing.io);
    }
    var abort: Abort = .{};
    const ctx: tools.Context = .{ .io = testing.io, .environ = .empty, .abort = &abort };
    const refreshed_call = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"cats\"}");
    try testing.expect(!refreshed_call.is_error);
    try testing.expectEqualStrings("found cats\n[image left out]", refreshed_call.text);

    const saved2 = try auth.load(testing.io, arena, auth_path);
    try testing.expectEqualStrings("acc-2", saved2.map.get(fake.url()).?.access.?);

    // Now break refresh to verify model gets disconnect error and user gets a new login URL.
    const notice_count = blk: {
        heard.lock.lockUncancelable(testing.io);
        defer heard.lock.unlock(testing.io);
        break :blk heard.texts.items.len;
    };
    {
        fake.lock.lockUncancelable(testing.io);
        fake.required_token = "acc-1";
        fake.reject_refresh = true;
        fake.lock.unlock(testing.io);
    }
    const failed_call = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"dogs\"}");
    try testing.expect(failed_call.is_error);
    try testing.expect(std.mem.find(u8, failed_call.text, "MCP server work disconnected") != null);

    const relogin = try heard.waitForSubstring("MCP server work requires login: ", notice_count);
    const url2 = relogin[std.mem.find(u8, relogin, "http://").?..];
    const redir2 = try extractQueryParam(arena, url2, "redirect_uri");
    const state2 = try extractQueryParam(arena, url2, "state");
    try hitCallbackUrl(try arena.print("{s}?code=ok&state={s}&iss={s}", .{ redir2, state2, fake.baseUrl() }));
    _ = try heard.waitForSubstring("MCP server work reconnected", notice_count);

    const after_relogin = listed[0].execute(listed[0], ctx, arena, "{\"q\":\"birds\"}");
    try testing.expect(!after_relogin.is_error);
    try testing.expectEqualStrings("found birds\n[image left out]", after_relogin.text);
}

test "MCP toolName sanitizes unsupported characters and caps length at 64" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("my_server__a_b_c", try toolName(arena, "my server", "a.b/c"));
    const long: [100]u8 = @splat('x');
    try testing.expectEqual(64, (try toolName(arena, "s", &long)).len);
}

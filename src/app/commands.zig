const std = @import("std");

const browser = @import("../base/browser.zig");
const Locked = @import("../base/locked.zig").Locked;
const termios = @import("../base/termios.zig");
const extension = @import("../lua/extension.zig");
const http_client = @import("../net/http.zig");
const oauth = @import("../net/oauth.zig");
const auth = @import("../providers/auth.zig");
const config = @import("../providers/config.zig");
const helpers = @import("../testing.zig");
const mcp = @import("../tools/mcp.zig");

pub fn authCommand(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    settings: extension.Host.Settings,
    args: []const []const u8,
) !u8 {
    var out_buffer: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    defer out.interface.flush() catch {};
    const path = auth.filePath(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => {
            try out.interface.writeAll("cannot find the credential file: HOME is not set\n");
            return 1;
        },
    };
    if (args.len == 2 and std.mem.startsWith(u8, args[1], "mcp:")) {
        if (std.mem.eql(u8, args[0], "login") or std.mem.eql(u8, args[0], "logout")) {
            return mcpAuthCommand(
                gpa,
                arena,
                io,
                env,
                settings.mcp,
                path,
                args[0],
                args[1]["mcp:".len..],
                &out.interface,
            );
        }
    }
    var in_buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);

    var terminal: Terminal = .{ .io = io };
    defer terminal.showInput();

    return auth.command(
        arena,
        io,
        env,
        path,
        settings.providers,
        settings.auth,
        args,
        &in.interface,
        &out.interface,
        .{ .ctx = &terminal, .echo = Terminal.echo },
    );
}

fn mcpAuthCommand(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    servers: []const mcp.Server,
    auth_path: []const u8,
    action: []const u8,
    server_name: []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (server_name.len == 0) {
        try out.writeAll(auth.usage);
        return 2;
    }
    const target = for (servers) |srv| {
        if (std.mem.eql(u8, srv.name, server_name)) break srv;
    } else {
        try out.print("MCP server `{s}` is not configured in init.lua\n", .{
            server_name,
        });
        return 1;
    };
    const http_cfg = switch (target.transport) {
        .http => |h| h,
        .stdio => {
            try out.print("MCP server `{s}` uses stdio transport and does not use OAuth\n", .{
                server_name,
            });
            return 1;
        },
    };
    var missing: []const u8 = undefined;
    const expanded_url = config.expand(arena, http_cfg.url, env, &missing) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotSet => {
            try out.print("MCP server `{s}` URL needs ${{{s}}}, which is not set\n", .{
                server_name,
                missing,
            });
            return 1;
        },
    };
    const valid_url = config.httpUrl(expanded_url) catch {
        try out.print("MCP server `{s}` URL is not valid\n", .{
            server_name,
        });
        return 1;
    };
    const resource_key = oauth.canonicalResource(arena, valid_url) catch {
        try out.print("MCP server `{s}` URL is not valid\n", .{
            server_name,
        });
        return 1;
    };

    if (std.mem.eql(u8, action, "logout")) {
        if (mcp.listingsDir(arena, env)) |dir| {
            try mcp.deleteListing(arena, io, dir, http_cfg, valid_url);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => {},
        }
        const removed = try auth.removeEntry(gpa, io, auth_path, resource_key);
        if (!removed) {
            try out.print("no credential stored for MCP server {s}\n", .{server_name});
            return 1;
        }
        try out.print("removed credential for MCP server {s}\n", .{server_name});
        return 0;
    }

    for (http_cfg.headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
            try out.print(
                "MCP server `{s}` uses a static Authorization header; remove it to use OAuth\n",
                .{server_name},
            );
            return 1;
        }
    }

    var client_cfg = http_cfg.oauth;
    if (client_cfg.client_secret) |raw_secret| {
        client_cfg.client_secret = config.expand(arena, raw_secret, env, &missing) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotSet => {
                try out.print("MCP server `{s}` client_secret needs ${{{s}}}\n", .{
                    server_name,
                    missing,
                });
                return 1;
            },
        };
    }

    var http: http_client.Client = .{
        .allocator = gpa,
        .io = io,
        .own_roots = .{ .ssl_cert_file = env.get("SSL_CERT_FILE") },
        .proxies = try .fromEnviron(arena, env),
    };
    defer http.deinit();

    const challenge = try oauth.probeChallenge(arena, &http, valid_url);
    var diagnostics: oauth.Diagnostics = .{};

    var flow = oauth.startLogin(
        gpa,
        io,
        &http,
        valid_url,
        challenge,
        client_cfg,
        &diagnostics,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try out.print("MCP login failed for {s}: {s}\n", .{
            server_name,
            if (diagnostics.len > 0) diagnostics.message() else @errorName(err),
        });
        return 1;
    };
    defer flow.deinit();

    try out.print(
        "Open this URL to log in to MCP server {s}:\n{s}\nWaiting for authentication...\n",
        .{ server_name, flow.authorization_url },
    );

    try out.flush();
    var opener = io.concurrent(browser.open, .{ io, env, flow.authorization_url }) catch null;
    defer if (opener) |*task| task.cancel(io) catch |err| switch (err) {
        error.InvalidUrl, error.OpenFailed, error.Canceled => {},
    };

    const now_ms: i64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());

    const stored = flow.waitAndExchange(
        arena,
        now_ms,
        .fromSeconds(300),
        &diagnostics,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try out.print("MCP login failed for {s}: {s}\n", .{
            server_name,
            if (diagnostics.len > 0) diagnostics.message() else @errorName(err),
        });
        return 1;
    };

    try auth.saveEntry(
        gpa,
        io,
        auth_path,
        resource_key,
        .{ .kind = .{ .oauth = stored } },
    );

    try out.print("stored credentials for MCP server {s} in {s}\n", .{
        server_name,
        auth_path,
    });

    return 0;
}

const Terminal = struct {
    io: std.Io,
    saved: ?std.posix.termios = null,

    fn echo(ctx: *anyopaque, on: bool) void {
        const self: *Terminal = @ptrCast(@alignCast(ctx));
        if (on) {
            self.showInput();
        } else {
            self.hideInput();
        }
    }

    fn hideInput(self: *Terminal) void {
        const stdin: std.Io.File = .stdin();
        if (!(stdin.isTty(self.io) catch false)) return;
        const saved = termios.get(stdin.handle) catch return;
        var quiet = saved;
        quiet.lflag.ECHO = false;
        termios.set(stdin.handle, .FLUSH, quiet) catch return;

        if (self.saved == null) {
            self.saved = saved;
        }
    }

    fn showInput(self: *Terminal) void {
        const saved = self.saved orelse return;
        // ziglint-ignore: Z026 -- best-effort terminal echo restore on exit
        termios.set(std.Io.File.stdin().handle, .FLUSH, saved) catch {};
    }
};

const testing = std.testing;

const MockOAuth = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    group: std.Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    base_buf: [64]u8 = undefined,
    base_len: usize = 0,

    fn start(self: *MockOAuth, io: std.Io) !void {
        const addr: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
        const listener = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{ .io = io, .listener = listener };
        errdefer self.listener.deinit(io);
        const base = try std.mem.print(&self.base_buf, "http://127.0.0.1:{d}", .{
            listener.socket.address.getPort(),
        });
        self.base_len = base.len;
        try self.group.concurrent(io, acceptLoop, .{self});
    }

    fn baseUrl(self: *const MockOAuth) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    fn deinit(self: *MockOAuth) void {
        self.stopped.store(true, .release);
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
        self.* = undefined;
    }

    fn acceptLoop(self: *MockOAuth) void {
        while (!self.stopped.load(.acquire)) {
            const conn = self.listener.accept(self.io) catch return;
            self.group.async(self.io, handleConn, .{ self, conn });
        }
    }

    fn handleConn(self: *MockOAuth, conn: std.Io.net.Stream) void {
        defer conn.close(self.io);
        // ziglint-ignore: Z026 -- test mock connection teardown ignores client disconnects
        self.serve(conn) catch {};
    }

    fn serve(self: *MockOAuth, conn: std.Io.net.Stream) !void {
        var rbuf: [4096]u8 = undefined;
        var wbuf: [4096]u8 = undefined;
        var reader = conn.reader(self.io, &rbuf);
        var writer = conn.writer(self.io, &wbuf);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (!self.stopped.load(.acquire)) {
            var req = http.receiveHead() catch return;
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const base = self.baseUrl();
            const target = req.head.target;
            if (std.mem.eql(u8, target, "/mcp")) {
                try req.respond("", .{ .status = .unauthorized });
            } else if (std.mem.eql(u8, target, "/.well-known/oauth-protected-resource/mcp")) {
                const body = try arena.print(
                    "{{\"resource\":\"{s}/mcp\",\"authorization_servers\":[\"{s}\"]}}",
                    .{ base, base },
                );
                try respondJson(&req, body);
            } else if (std.mem.eql(u8, target, "/.well-known/oauth-authorization-server")) {
                const body = try arena.print(
                    "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/authorize\"," ++
                        "\"token_endpoint\":\"{s}/token\",\"code_challenge_methods_supported\":[\"S256\"]}}",
                    .{ base, base, base },
                );
                try respondJson(&req, body);
            } else if (std.mem.eql(u8, target, "/token")) {
                var body_buf: [2048]u8 = undefined;
                _ = try req.readerExpectNone(&body_buf).discardRemaining();
                try respondJson(&req, "{\"access_token\":\"tok-1\",\"token_type\":\"Bearer\",\"expires_in\":3600}");
            } else {
                try req.respond("not found", .{ .status = .not_found });
            }
        }
    }

    fn respondJson(req: *std.http.Server.Request, body: []const u8) !void {
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }
};

const SyncWriter = struct {
    io: std.Io,
    buf: Locked(std.ArrayList(u8)) = .init(.empty),
    ready: std.Io.Event = .unset,
    scratch: [256]u8 = undefined,
    writer: std.Io.Writer = undefined,

    fn init(self: *SyncWriter, io: std.Io) void {
        self.* = .{ .io = io };
        self.writer = .{
            .vtable = &.{ .drain = drain },
            .buffer = &self.scratch,
        };
    }

    fn deinit(self: *SyncWriter) void {
        self.buf.inner.deinit(testing.allocator);
        self.* = undefined;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SyncWriter = @fieldParentPtr("writer", w);
        const guard = self.buf.lock(self.io);
        defer guard.unlock(self.io);
        if (w.end > 0) {
            guard.value.appendSlice(testing.allocator, w.buffered()) catch return error.WriteFailed;
            w.end = 0;
        }
        var consumed: usize = 0;
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |chunk| {
                guard.value.appendSlice(testing.allocator, chunk) catch return error.WriteFailed;
                consumed += chunk.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                guard.value.appendSlice(testing.allocator, last) catch return error.WriteFailed;
                consumed += last.len;
            }
        }
        if (std.mem.find(u8, guard.value.items, "Waiting for authentication...\n") != null) {
            self.ready.set(self.io);
        }
        return consumed;
    }

    fn copyBytes(self: *SyncWriter, arena: std.mem.Allocator) ![]const u8 {
        const guard = self.buf.lock(self.io);
        defer guard.unlock(self.io);
        return arena.dupe(u8, guard.value.items);
    }
};

fn completeAuthUrl(io: std.Io, auth_url: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q = std.mem.findScalar(u8, auth_url, '?') orelse return error.MissingQuery;
    var redirect_uri: ?[]const u8 = null;
    var state: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, auth_url[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const raw = try arena.dupe(u8, pair[eq + 1 ..]);
        const val = std.Uri.percentDecodeInPlace(raw);
        if (std.mem.eql(u8, key, "redirect_uri")) redirect_uri = val;
        if (std.mem.eql(u8, key, "state")) state = val;
    }
    const cb = try arena.print("{s}?code=ok&state={s}", .{
        redirect_uri orelse return error.MissingRedirect,
        state orelse return error.MissingState,
    });
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var req = try client.request(.GET, try std.Uri.parse(cb), .{});
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead();
    var buf: [512]u8 = undefined;
    _ = try resp.reader(&buf).discardRemaining();
}

fn completeFromFile(io: std.Io, path: []const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(10));
    while (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline.nanoseconds) {
        if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096))) |url| {
            if (url.len > 0) {
                // ziglint-ignore: Z026 -- test helper exits if callback fails
                completeAuthUrl(io, url) catch {};
                return;
            }
        } else |_| {}
        io.sleep(.fromMilliseconds(10), .awake) catch return;
    }
}

fn completeFromWriter(io: std.Io, sink: *SyncWriter) void {
    sink.ready.wait(io) catch return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = sink.copyBytes(arena) catch return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "http://127.0.0.1:")) {
            // ziglint-ignore: Z026 -- test helper exits if callback fails
            completeAuthUrl(io, line) catch {};
            return;
        }
    }
}

test "mcpAuthCommand opens the login URL in $BROWSER and cancels a lingering opener" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockOAuth = undefined;
    try mock.start(io);
    defer mock.deinit();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const opened = try std.Io.Dir.path.join(arena, &.{ tmp.path(), "opened" });
    const script = try std.Io.Dir.path.join(arena, &.{ tmp.path(), "browser" });
    const auth_path = try std.Io.Dir.path.join(arena, &.{ tmp.path(), "auth.json" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = script,
        .data = try arena.print("#!/bin/sh\nprintf '%s' \"$1\" > '{s}'\nexec sleep 30\n", .{opened}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var env = try tmp.env(arena);
    try env.put("BROWSER", script);
    try env.put("PATH", "/usr/bin:/bin");

    const mcp_url = try arena.print("{s}/mcp", .{mock.baseUrl()});
    const servers = [_]mcp.Server{.{
        .name = "demo",
        .transport = .{ .http = .{ .url = mcp_url, .oauth = .{ .client_id = "test-client" } } },
    }};

    var bg = try io.concurrent(completeFromFile, .{ io, opened });
    defer bg.cancel(io);

    var sink: SyncWriter = undefined;
    sink.init(io);
    defer sink.deinit();
    const code = try mcpAuthCommand(
        testing.allocator,
        arena,
        io,
        &env,
        &servers,
        auth_path,
        "login",
        "demo",
        &sink.writer,
    );
    bg.await(io);
    try testing.expectEqual(@as(u8, 0), code);

    const url = try std.Io.Dir.cwd().readFileAlloc(io, opened, arena, .limited(4096));
    const expected_prefix = try arena.print("{s}/authorize?", .{mock.baseUrl()});
    try testing.expectStringStartsWith(url, expected_prefix);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, saved, "\"tok-1\"") != null);
}

test "mcpAuthCommand still completes login when $BROWSER fails" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockOAuth = undefined;
    try mock.start(io);
    defer mock.deinit();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const auth_path = try std.Io.Dir.path.join(arena, &.{ tmp.path(), "auth.json" });
    var env = try tmp.env(arena);
    try env.put("BROWSER", "/nonexistent/browser");

    const mcp_url = try arena.print("{s}/mcp", .{mock.baseUrl()});
    const servers = [_]mcp.Server{.{
        .name = "demo",
        .transport = .{ .http = .{ .url = mcp_url, .oauth = .{ .client_id = "test-client" } } },
    }};

    var sink: SyncWriter = undefined;
    sink.init(io);
    defer sink.deinit();

    var bg = try io.concurrent(completeFromWriter, .{ io, &sink });
    defer bg.cancel(io);

    const code = try mcpAuthCommand(
        testing.allocator,
        arena,
        io,
        &env,
        &servers,
        auth_path,
        "login",
        "demo",
        &sink.writer,
    );
    bg.await(io);
    try testing.expectEqual(@as(u8, 0), code);

    const saved = try std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, saved, "\"tok-1\"") != null);
}

const std = @import("std");

const auth = @import("../providers/auth.zig");
const config = @import("../providers/config.zig");
const extension = @import("../lua/extension.zig");
const mcp = @import("../tools/mcp.zig");
const oauth = @import("../net/oauth.zig");
const http_client = @import("../net/http.zig");
const docs = @import("../prompt/docs.zig");
const termios = @import("../base/termios.zig");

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
    // ziglint-ignore: Z026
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
        .ssl_cert_file = env.get("SSL_CERT_FILE"),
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

pub fn docsCommand(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) !u8 {
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    defer out.interface.flush() catch {};
    var err_buffer: [256]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    defer err.interface.flush() catch {};
    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    return docs.command(arena, io, try docs.dir(arena, io, exe), args, &out.interface, &err.interface);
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
        const stdin = std.Io.File.stdin();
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
        // ziglint-ignore: Z026
        termios.set(std.Io.File.stdin().handle, .FLUSH, saved) catch {};
    }
};

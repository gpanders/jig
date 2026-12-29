//! Built-in HTTP/SSE proxy for the Jig web UI (`jig web`).
//! Talks to Jig cores strictly over their Unix socket / stdio protocol.

const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const web_ui = @import("web_ui");

const browser = @import("../base/browser.zig");
const cli = @import("../base/cli.zig");
const handover = @import("../base/handover.zig");
const Locked = @import("../base/locked.zig").Locked;
const workaround = @import("../base/workaround.zig");
const net_http = @import("../net/http.zig");
const ws = @import("../net/ws.zig");
const wire = @import("../protocol/wire.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const helpers = @import("../testing.zig");
const Bridge = @import("Bridge.zig");
const Cores = @import("Cores.zig");
const StatusFeed = @import("StatusFeed.zig");
const Subscribers = @import("Subscribers.zig");
const Watcher = @import("Watcher.zig");

const heartbeat_ms: u64 = 15_000;
const close_wait: Io.Duration = .fromSeconds(1);
const max_rpc_body_bytes: usize = 64 << 20;
const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const max_sse_batch_events: usize = 256;

const max_sse_batch_bytes: usize = 256 * 1024;

const EmbeddedAsset = struct {
    gzip: []const u8,
    content_type: []const u8,
    etag: []const u8,
    gzip_etag: []const u8,
};

const DiskAsset = struct {
    content: []const u8,
    content_type: []const u8,
};

const asset_cache_control = "private, no-cache";

/// An endpoint of the HTTP API. Every endpoint needs the token.
pub const Route = struct {
    method: http.Method,
    path: []const u8,
    handler: Handler,

    const Handler = union(enum) {
        respond: *const fn (self: *App, arena: Allocator, req: *http.Server.Request, query_raw: []const u8) void,
        /// Takes over the connection, which closes when the handler returns.
        take: *const fn (
            self: *App,
            arena: Allocator,
            req: *http.Server.Request,
            query_raw: []const u8,
            stream: Io.net.Stream,
        ) void,
    };

    fn find(method: http.Method, path: []const u8) ?Route {
        for (routes) |route| {
            if (route.method == method and std.mem.eql(u8, route.path, path)) return route;
        }
        return null;
    }
};

pub const routes = [_]Route{
    .{ .method = .GET, .path = "/connect", .handler = .{ .take = App.handleConnect } },
    .{ .method = .GET, .path = "/events", .handler = .{ .take = App.handleEvents } },
    .{ .method = .GET, .path = "/sessions", .handler = .{ .respond = App.handleSessions } },
    .{ .method = .GET, .path = "/status", .handler = .{ .respond = App.handleStatus } },
    .{ .method = .GET, .path = "/push", .handler = .{ .respond = App.handlePushKey } },
    .{ .method = .GET, .path = "/dirs", .handler = .{ .respond = App.handleDirs } },
    .{ .method = .GET, .path = "/search", .handler = .{ .respond = App.handleSearch } },
    .{ .method = .POST, .path = "/rpc", .handler = .{ .respond = App.handleRpc } },
    .{ .method = .POST, .path = "/open", .handler = .{ .respond = App.handleOpen } },
    .{ .method = .POST, .path = "/unload", .handler = .{ .respond = App.handleUnload } },
    .{ .method = .POST, .path = "/push", .handler = .{ .respond = App.handlePushAdd } },
    .{ .method = .POST, .path = "/push/remove", .handler = .{ .respond = App.handlePushRemove } },
    .{ .method = .POST, .path = "/reload", .handler = .{ .respond = App.handleReload } },
    .{ .method = .DELETE, .path = "/sessions", .handler = .{ .respond = App.handleDelete } },
};

fn comptimeEtag(comptime data: []const u8, comptime suffix: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(data.len * 8 + 4096);
        const hash = std.hash.Wyhash.hash(0, data);
        return std.fmt.comptimePrint("\"{x:0>16}{s}\"", .{ hash, suffix });
    }
}

const embedded_assets: std.StaticStringMap(EmbeddedAsset) = .initComptime(embeddedAssets());

fn embeddedAssets() [web_ui.files.len]struct { []const u8, EmbeddedAsset } {
    var assets: [web_ui.files.len]struct { []const u8, EmbeddedAsset } = undefined;
    inline for (web_ui.files, &assets) |file, *asset| {
        const name, const gzip = file;
        asset.* = .{ "/" ++ name, .{
            .gzip = gzip,
            .content_type = comptime contentType(name),
            .etag = comptimeEtag(gzip, ""),
            .gzip_etag = comptimeEtag(gzip, "-gz"),
        } };
    }
    return assets;
}

const content_types: std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "html", "text/html; charset=utf-8" },
    .{ "js", "text/javascript; charset=utf-8" },
    .{ "mjs", "text/javascript; charset=utf-8" },
    .{ "css", "text/css; charset=utf-8" },
    .{ "json", "application/json" },
    .{ "map", "application/json" },
    .{ "webmanifest", "application/manifest+json" },
    .{ "txt", "text/plain; charset=utf-8" },
    .{ "svg", "image/svg+xml" },
    .{ "png", "image/png" },
    .{ "jpg", "image/jpeg" },
    .{ "jpeg", "image/jpeg" },
    .{ "gif", "image/gif" },
    .{ "webp", "image/webp" },
    .{ "ico", "image/x-icon" },
    .{ "woff", "font/woff" },
    .{ "woff2", "font/woff2" },
    .{ "wasm", "application/wasm" },
});

fn contentType(path: []const u8) []const u8 {
    const base = Io.Dir.path.basename(path);
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "application/octet-stream";
    return content_types.get(base[dot + 1 ..]) orelse "application/octet-stream";
}

pub const usage =
    \\Usage:
    \\  jig web [--port PORT] [--jig PATH] [--token-file PATH] [--assets-dir DIR] [-- CORE ARGS...]
    \\  jig web --attach TARGET [--port PORT] [--jig PATH] [--token-file PATH] [--assets-dir DIR]
    \\
;

pub const AttachTarget = union(enum) {
    unix: []const u8,
    session: []const u8,
};

pub const Options = struct {
    port: u16 = 7419,
    jig: ?[]const u8 = null,
    attach: ?AttachTarget = null,
    token_file: ?[]const u8 = null,
    assets_dir: ?[]const u8 = null,
    help: bool = false,
    core_args: []const []const u8 = &.{},
};

pub const ParseError = error{
    MissingValue,
    InvalidPort,
    UnknownFlag,
    InvalidAttachTarget,
    CoreArgsWithAttach,
    OutOfMemory,
};

const WebRaw = struct {
    port: u16 = 7419,
    jig: ?[]const u8 = null,
    attach: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    assets_dir: ?[]const u8 = null,
};

pub fn parseArgs(arena: Allocator, args: []const []const u8, bad_arg: *[]const u8) ParseError!Options {
    var diag: cli.Diagnostic = .{};
    const parsed = cli.parse(WebRaw, args, .{ .stop_at_positional = true }, &diag) catch {
        switch (diag.kind) {
            .missing_value => return error.MissingValue,
            .invalid_value => {
                bad_arg.* = diag.value;
                return error.InvalidPort;
            },
            else => {
                bad_arg.* = if (diag.flag.len > 0) diag.flag else diag.value;
                return error.UnknownFlag;
            },
        }
    };
    if (parsed.help) return .{ .help = true };

    const raw = parsed.options;
    const target: ?AttachTarget = if (raw.attach) |val|
        parseAttachTarget(val) catch {
            bad_arg.* = val;
            return error.InvalidAttachTarget;
        }
    else
        null;

    const core_args = if (parsed.rest.len > 0) try arena.dupe([]const u8, parsed.rest) else &.{};
    if (target != null and core_args.len > 0) return error.CoreArgsWithAttach;
    return .{
        .port = raw.port,
        .jig = raw.jig,
        .attach = target,
        .token_file = raw.token_file,
        .assets_dir = raw.assets_dir,
        .core_args = core_args,
    };
}

fn parseAttachTarget(raw: []const u8) error{InvalidAttachTarget}!AttachTarget {
    const unix_prefix = "unix://";
    if (std.mem.startsWith(u8, raw, unix_prefix)) {
        const path = raw[unix_prefix.len..];
        if (!Io.Dir.path.isAbsolute(path)) return error.InvalidAttachTarget;
        return .{ .unix = path };
    }
    if (raw.len == 0 or raw[0] == '-' or std.mem.findScalar(u8, raw, ':') != null) {
        return error.InvalidAttachTarget;
    }
    if (!session_dirs.validSessionId(raw)) return error.InvalidAttachTarget;
    return .{ .session = raw };
}

var sig_stop: std.atomic.Value(bool) = .init(false);
var sig_reload: std.atomic.Value(bool) = .init(false);

fn handleStopSignal(_: std.posix.SIG) callconv(.c) void {
    sig_stop.store(true, .release);
}

fn handleReloadSignal(_: std.posix.SIG) callconv(.c) void {
    sig_reload.store(true, .release);
}

fn installSignals() void {
    sig_stop.store(false, .release);
    sig_reload.store(false, .release);
    const empty = std.posix.sigemptyset();
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = empty,
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ignore, null);
    var on_stop: std.posix.Sigaction = .{
        .handler = .{ .handler = handleStopSignal },
        .mask = empty,
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &on_stop, null);
    on_stop.flags = std.posix.SA.RESETHAND;
    std.posix.sigaction(.INT, &on_stop, null);
    const on_reload: std.posix.Sigaction = .{
        .handler = .{ .handler = handleReloadSignal },
        .mask = empty,
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &on_reload, null);
}

/// Entry point for `jig web`. `docs_dir` is the installed docs directory, or null.
pub fn command(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    taken: handover.Taken,
    docs_dir: ?[]const u8,
) !u8 {
    var bad_arg: []const u8 = "";
    const opts = parseArgs(arena, args[2..], &bad_arg) catch |err| {
        reportParseError(io, "web", err, bad_arg);
        return 2;
    };
    if (opts.help) {
        writeStdout(io, usage);
        return 0;
    }
    return serve(gpa, arena, io, env, args, taken, opts, docs_dir, null);
}

pub const docs_usage =
    \\Usage:
    \\  jig docs [--port PORT] [TOPIC...]
    \\
;

pub const DocsOptions = struct {
    port: u16 = 0,
    /// The words of the topic, joined with spaces. Owned by the caller's allocator.
    topic: []const u8 = "",
    help: bool = false,
};

/// Parses the arguments of `jig docs`. Options and topic words may come in any order.
pub fn parseDocsArgs(gpa: Allocator, args: []const []const u8, bad_arg: *[]const u8) ParseError!DocsOptions {
    var opts: DocsOptions = .{};
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            for (args[i + 1 ..]) |word| try words.append(gpa, word);
            break;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.help = true;
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            opts.port = std.fmt.parseInt(u16, args[i], 10) catch {
                bad_arg.* = args[i];
                return error.InvalidPort;
            };
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            const val = arg["--port=".len..];
            opts.port = std.fmt.parseInt(u16, val, 10) catch {
                bad_arg.* = val;
                return error.InvalidPort;
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            bad_arg.* = arg;
            return error.UnknownFlag;
        } else {
            try words.append(gpa, arg);
        }
    }
    opts.topic = try std.mem.join(gpa, " ", words.items);
    return opts;
}

/// Entry point for `jig docs`: serves the docs in the bundled web UI and opens them in a browser.
pub fn docsCommand(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    taken: handover.Taken,
    docs_dir: ?[]const u8,
) !u8 {
    var bad_arg: []const u8 = "";
    const opts = parseDocsArgs(arena, args[2..], &bad_arg) catch |err| {
        reportParseError(io, "docs", err, bad_arg);
        return 2;
    };
    if (opts.help) {
        writeStdout(io, docs_usage);
        return 0;
    }
    const dir = docs_dir orelse {
        reportErr("jig docs: the docs are not installed next to this program\n", io, .{});
        return 1;
    };
    if (web_ui.files.len == 0) {
        writeStdout(io, try arena.print("{s}\n", .{dir}));
        reportErr("jig docs: this jig has no bundled web UI, so the docs are only on disk\n", io, .{});
        return 1;
    }
    var page: std.ArrayList(u8) = .empty;
    try page.appendSlice(arena, "/docs.html");
    if (opts.topic.len > 0) {
        try page.appendSlice(arena, "?q=");
        try appendQueryValue(arena, &page, opts.topic);
    }
    return serve(gpa, arena, io, env, args, taken, .{ .port = opts.port }, dir, page.items);
}

fn appendQueryValue(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~", byte) != null) {
            try out.append(arena, byte);
        } else {
            try out.print(arena, "%{X:0>2}", .{byte});
        }
    }
}

fn openDocs(io: Io, env: *const std.process.Environ.Map, url: []const u8) void {
    browser.open(io, env, url) catch |err| switch (err) {
        error.Canceled => {},
        error.InvalidUrl, error.OpenFailed => reportErr(
            "jig docs: cannot open a browser, so open the address above\n",
            io,
            .{},
        ),
    };
}

/// Serves the protocol, the web UI, and the docs. With `docs_page`, prints the address of that page
/// instead of the UI's and opens it in a browser.
fn serve(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    taken: handover.Taken,
    opts: Options,
    docs_dir: ?[]const u8,
    docs_page: ?[]const u8,
) !u8 {
    const runtime_parent = runtime.runtimeParent(arena, io, env) catch |err| {
        reportErr("cannot locate runtime directory: {t}\n", io, .{err});
        return 1;
    };
    const sessions_root: ?[]const u8 = session_dirs.root(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };

    var live_sock: ?[]const u8 = null;
    var resume_session: ?struct { id: []const u8, cwd: []const u8 } = null;
    if (opts.attach) |target| switch (target) {
        .unix => |path| {
            if (!Cores.socketAccepts(io, path)) {
                reportErr("jig web: cannot connect to core socket {s}\n", io, .{path});
                return 1;
            }
            live_sock = path;
        },
        .session => |sid| {
            if (try runtime.liveSocket(arena, io, runtime_parent, sid)) |path| {
                if (Cores.socketAccepts(io, path)) live_sock = path;
            }
            if (live_sock == null) {
                const cwd: ?[]const u8 = if (sessions_root) |root|
                    try session_dirs.findSessionCwd(arena, io, root, sid)
                else
                    null;
                const found_cwd = cwd orelse {
                    reportErr("jig web: session {s} not found\n", io, .{sid});
                    return 1;
                };
                const resume_cwd = try session_dirs.resolveResumeCwd(
                    arena,
                    io,
                    sessions_root,
                    sid,
                    found_cwd,
                    null,
                );
                resume_session = .{ .id = sid, .cwd = resume_cwd orelse "" };
            }
        },
    };

    const own_exe = try std.process.executablePathAlloc(io, arena);

    const last: ?LastServer = taken.as(LastServer, arena);
    const token = if (opts.token_file) |path| loadToken(arena, io, path) catch |err| {
        reportErr("jig web: cannot load token: {t}\n", io, .{err});
        return 1;
    } else if (last) |server| server.token else try randomToken(arena, io);
    const port = if (last) |server| server.port else opts.port;

    const address: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
    const listener = address.listen(io, .{ .reuse_address = true }) catch |err| {
        reportErr("jig web: cannot listen on 127.0.0.1:{d}: {t}\n", io, .{ port, err });
        return 1;
    };
    const bound_port = listener.socket.address.getPort();
    const url = if (docs_page) |page|
        try arena.print("http://127.0.0.1:{d}{s}", .{ bound_port, page })
    else
        try arena.print("http://127.0.0.1:{d}/?token={s}", .{ bound_port, token });

    installSignals();

    var app: App = undefined;
    try app.init(gpa, arena, io, env, .{
        .listener = listener,
        .port = bound_port,
        .token = token,
        .jig_exe = opts.jig orelse own_exe,
        .own_exe = own_exe,
        .core_args = opts.core_args,
        .runtime_parent = runtime_parent,
        .sessions_root = sessions_root,
        .assets_dir = opts.assets_dir,
        .docs_dir = docs_dir,
        .push_file = if (docs_page != null) null else if (sessions_root) |sessions|
            try Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(sessions) orelse "", "web-push.json" })
        else
            null,
    });

    if (last) |server| for (server.cores) |kept| {
        const adopted = app.cores.adoptCore(kept) catch {
            if (kept.stdin >= 3) (Io.File{ .handle = kept.stdin, .flags = .{ .nonblocking = false } }).close(io);
            if (kept.stdout >= 3) (Io.File{ .handle = kept.stdout, .flags = .{ .nonblocking = false } }).close(io);
            continue;
        };
        if (resume_session) |res| if (std.mem.eql(u8, kept.id, res.id)) {
            app.cores.setFirst(.{ .spawned = adopted });
        };
    };

    if (!app.cores.hasFirst()) {
        if (live_sock) |path| {
            app.cores.setFirst(.{ .live = path });
        } else if (resume_session) |res| {
            const spawn_args = [_][]const u8{ "--session", res.id };
            app.cores.setFirst(.{ .spawned = app.cores.startCore(&spawn_args, res.cwd) catch |err| {
                _ = app.close();
                reportErr("jig web: cannot resume session {s}: {t}\n", io, .{ res.id, err });
                return 1;
            } });
        }
    }

    writeStdout(io, try arena.print("{s}\n", .{url}));
    var opener = if (docs_page != null) io.concurrent(openDocs, .{ io, env, url }) catch null else null;
    defer if (opener) |*task| task.cancel(io);

    const result = app.run();
    if (result == .reload) {
        const kept = try app.prepareReload(arena);
        defer for (kept.files) |file| file.close(io);
        return handover.replace(arena, io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{own_exe}, args[1..] }),
            .environ_map = env,
            .files = kept.files,
        }, LastServer{ .port = bound_port, .token = token, .cores = kept.cores });
    }
    const core_code = app.close();
    return if (resume_session != null) core_code else 0;
}

/// The state that a server passes to the server that replaces it.
const LastServer = struct {
    port: u16,
    token: []const u8,
    cores: []const Cores.KeptCore = &.{},
};

/// The token in the file at `path`. Writes a new token there when it has none.
pub fn loadToken(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096))) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const generated = try randomToken(arena, io);
    if (Io.Dir.path.dirname(path)) |parent| {
        _ = try Io.Dir.cwd().createDirPathStatus(io, parent, private_dir);
    }
    const file = Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = private_file,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const raw = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            return if (trimmed.len > 0) trimmed else generated;
        },
        else => return err,
    };
    defer file.close(io);
    const line = try arena.print("{s}\n", .{generated});
    try file.writeStreamingAll(io, line);
    return generated;
}

fn randomToken(arena: Allocator, io: Io) Allocator.Error![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const encoded = try arena.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(bytes.len));
    return std.base64.url_safe_no_pad.Encoder.encode(encoded, &bytes);
}

pub const AppConfig = struct {
    listener: Io.net.Server,
    port: u16,
    token: []const u8,
    jig_exe: []const u8,
    /// The file that replaces this server on a reload.
    own_exe: ?[]const u8 = null,
    core_args: []const []const u8,
    runtime_parent: []const u8,
    sessions_root: ?[]const u8,
    assets_dir: ?[]const u8,
    /// The installed docs, served under `/doc/`. Null serves none.
    docs_dir: ?[]const u8 = null,
    /// Keeps the push subscriptions. Null turns push notifications off.
    push_file: ?[]const u8 = null,
};

pub const RunOutcome = enum { stop, reload };

pub const App = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    listener: Io.net.Server,
    port: u16,
    token: []const u8,
    own_exe: ?[]const u8,
    host_ip: []const u8,
    host_local: []const u8,
    assets_dir: ?[]const u8,
    docs_dir: ?[]const u8,
    cores: Cores,
    bridge: Bridge,
    status: StatusFeed,
    connections: Io.Group = .init,
    streams: Locked(StreamsState) = .init(.{}),
    stop_requested: std.atomic.Value(bool) = .init(false),
    reload_requested: std.atomic.Value(bool) = .init(false),
    wake: Io.Event = .unset,
    push: ?Push = null,

    const Push = struct {
        client: net_http.Client,
        subscribers: Subscribers,
        watcher: Watcher,

        fn init(self: *Push, gpa: Allocator, io: Io, path: []const u8, runtime_parent: []const u8) !void {
            self.client = .{ .allocator = gpa, .io = io };
            errdefer self.client.deinit();
            self.subscribers = try .init(gpa, io, path, &self.client);
            self.watcher = .{
                .gpa = gpa,
                .io = io,
                .runtime_parent = runtime_parent,
                .subscribers = &self.subscribers,
            };
        }

        fn deinit(self: *Push) void {
            self.watcher.deinit();
            self.subscribers.deinit();
            self.client.deinit();
            self.* = undefined;
        }
    };

    const StreamsState = struct {
        active: std.ArrayList(Io.net.Stream) = .empty,
        closing: bool = false,
    };

    pub fn init(
        self: *App,
        gpa: Allocator,
        arena: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        cfg: AppConfig,
    ) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .listener = cfg.listener,
            .port = cfg.port,
            .token = cfg.token,
            .own_exe = cfg.own_exe,
            .host_ip = try arena.print("127.0.0.1:{d}", .{cfg.port}),
            .host_local = try arena.print("localhost:{d}", .{cfg.port}),
            .assets_dir = cfg.assets_dir,
            .docs_dir = cfg.docs_dir,
            .cores = undefined,
            .bridge = undefined,
            .status = undefined,
        };
        try self.cores.init(gpa, io, env, cfg.jig_exe, cfg.core_args, cfg.runtime_parent, cfg.sessions_root);
        self.bridge.init(gpa, io, cfg.runtime_parent);
        self.bridge.cores = &self.cores;
        self.status = .{ .gpa = gpa, .io = io, .cores = &self.cores, .bridge = &self.bridge };
        if (cfg.push_file) |path| {
            self.push = @as(Push, undefined);
            if (self.push) |*push| push.init(gpa, io, path, cfg.runtime_parent) catch |err| {
                reportErr("jig web: push notifications are off: cannot read {s}: {t}\n", io, .{ path, err });
                self.push = null;
            };
        }
    }

    pub fn close(self: *App) u8 {
        if (self.push) |*push| push.deinit();
        self.streams.inner.active.deinit(self.gpa);
        self.status.deinit();
        self.bridge.deinit();
        self.listener.deinit(self.io);
        const code = self.cores.close();
        self.* = undefined;
        return code;
    }

    pub fn prepareReload(self: *App, arena: Allocator) !Cores.ReloadHandover {
        if (self.push) |*push| push.deinit();
        self.streams.inner.active.deinit(self.gpa);
        self.status.deinit();
        self.bridge.deinit();
        self.listener.deinit(self.io);
        const kept = try self.cores.prepareReload(arena);
        self.* = undefined;
        return kept;
    }

    pub fn requestStop(self: *App) void {
        self.stop_requested.store(true, .release);
        self.wake.set(self.io);
        self.cores.changed.set(self.io);
    }

    /// Reports whether the file that replaces this server exists and can run.
    fn canReload(self: *const App) bool {
        const exe = self.own_exe orelse return true;
        Io.Dir.cwd().access(self.io, exe, .{ .execute = true }) catch return false;
        return true;
    }

    pub fn requestReload(self: *App) void {
        self.reload_requested.store(true, .release);
        self.stop_requested.store(true, .release);
        self.wake.set(self.io);
        self.cores.changed.set(self.io);
    }

    pub fn run(self: *App) RunOutcome {
        var accept_task = self.io.concurrent(acceptLoop, .{self}) catch return .stop;
        var push_task = if (self.push) |*push| self.io.concurrent(Watcher.run, .{&push.watcher}) catch null else null;
        var status_task = self.io.concurrent(StatusFeed.run, .{&self.status}) catch null;
        self.watchLoop();
        self.status.stop();
        if (status_task) |*task| task.await(self.io);
        if (self.push) |*push| push.watcher.stop();
        if (push_task) |*task| task.cancel(self.io);
        self.stop_requested.store(true, .release);
        accept_task.cancel(self.io);

        const reload = !sig_stop.load(.acquire) and
            (self.reload_requested.load(.acquire) or sig_reload.load(.acquire));
        if (reload) {
            self.bridge.notifyReload(250);
        }
        self.bridge.closeAll();
        self.shutdownStreams();
        self.connections.cancel(self.io);
        return if (reload) .reload else .stop;
    }

    fn registerStream(self: *App, stream: Io.net.Stream) bool {
        const guard = self.streams.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.closing) return false;
        guard.value.active.append(self.gpa, stream) catch return false;
        return true;
    }

    fn unregisterStream(self: *App, stream: Io.net.Stream) void {
        const guard = self.streams.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.active.items, 0..) |item, idx| {
            if (item.socket.handle == stream.socket.handle) {
                _ = guard.value.active.swapRemove(idx);
                return;
            }
        }
    }

    fn shutdownStreams(self: *App) void {
        const guard = self.streams.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.closing = true;
        for (guard.value.active.items) |stream| {
            // ziglint-ignore: Z026
            stream.shutdown(self.io, .both) catch {};
        }
    }

    fn watchLoop(self: *App) void {
        while (true) {
            if (self.stop_requested.load(.acquire) or sig_stop.load(.acquire)) return;
            if (sig_reload.load(.acquire)) {
                if (self.canReload()) return;
                sig_reload.store(false, .release);
                reportErr("jig web: cannot restart: {s} cannot run\n", self.io, .{self.own_exe orelse ""});
            }
            if (self.shouldExit()) return;
            self.cores.changed.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(100),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            self.cores.changed.reset();
        }
    }

    fn shouldExit(self: *App) bool {
        return self.cores.shouldExit(&self.bridge, Bridge.hasClientsOpaque);
    }

    fn acceptLoop(self: *App) void {
        while (!self.stop_requested.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.Canceled => return,
                error.ConnectionAborted => continue,
                else => {
                    self.io.sleep(runtime.accept_retry, .awake) catch return;
                    continue;
                },
            };
            self.connections.concurrent(self.io, handleConnection, .{ self, stream }) catch {
                stream.close(self.io);
            };
        }
    }

    fn handleConnection(self: *App, stream: Io.net.Stream) void {
        defer stream.close(self.io);
        if (!self.registerStream(stream)) return;
        defer self.unregisterStream(stream);
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var server: http.Server = .init(&reader.interface, &writer.interface);

        while (!self.stop_requested.load(.acquire)) {
            var req = server.receiveHead() catch return;
            const keep_going = self.handleRequest(&req, stream);
            if (!keep_going) return;
        }
    }

    fn handleRequest(self: *App, req: *http.Server.Request, stream: Io.net.Stream) bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // req.head.target aliases handleConnection's read_buf, which readBody overwrites.
        const target = arena.dupe(u8, req.head.target) catch {
            respondText(req, .internal_server_error, "oom\n");
            return false;
        };
        const qmark = std.mem.findScalar(u8, target, '?');
        const path = if (qmark) |idx| target[0..idx] else target;
        const query_raw = if (qmark) |idx| target[idx + 1 ..] else "";
        const method = req.head.method;
        const keep_alive = req.head.keep_alive;

        const route: ?Route = .find(method, path);
        const is_file = route == null and method == .GET;
        const allowed = is_file or (fromPage(req) and self.tokenAllowed(arena, query_raw));
        if (!self.hostAllowed(req) or !allowed) {
            respondText(req, .forbidden, "forbidden\n");
            return false;
        }

        if (route) |found| {
            switch (found.handler) {
                .respond => |respond| respond(self, arena, req, query_raw),
                .take => |take| {
                    take(self, arena, req, query_raw, stream);
                    return false;
                },
            }
            return keep_alive and !self.stop_requested.load(.acquire);
        }
        switch (method) {
            .GET => self.handleFile(arena, req, path),
            .POST, .DELETE => respondText(req, .not_found, "not found\n"),
            else => {
                respondText(req, .method_not_allowed, "method not allowed\n");
                return false;
            },
        }
        return keep_alive;
    }

    fn hostAllowed(self: *const App, req: *const http.Server.Request) bool {
        var it = req.iterateHeaders();
        while (it.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "host")) {
                return std.mem.eql(u8, hdr.value, self.host_ip) or
                    std.mem.eql(u8, hdr.value, self.host_local);
            }
        }
        return false;
    }

    /// Whether the request can be from the UI's own page. Browsers state where a
    /// request comes from. Other clients send no such header.
    fn fromPage(req: *const http.Server.Request) bool {
        var it = req.iterateHeaders();
        while (it.next()) |hdr| {
            if (!std.ascii.eqlIgnoreCase(hdr.name, "sec-fetch-site")) continue;
            return std.mem.eql(u8, hdr.value, "same-origin") or std.mem.eql(u8, hdr.value, "none");
        }
        return true;
    }

    fn tokenAllowed(self: *const App, arena: Allocator, query_raw: []const u8) bool {
        const given = queryParam(arena, query_raw, "token") catch return false;
        const found = given orelse return false;
        return constantTimeEql(found, self.token);
    }

    fn handleSessions(self: *App, arena: Allocator, req: *http.Server.Request, query_raw: []const u8) void {
        const all_val = (queryParam(arena, query_raw, "all") catch null) orelse "0";
        const show_all = std.mem.eql(u8, all_val, "1") or std.mem.eql(u8, all_val, "true");
        const cwd = (queryParam(arena, query_raw, "cwd") catch null) orelse "";
        const body = self.cores.listSessionsJson(arena, show_all, cwd) catch {
            return respondText(req, .internal_server_error, "failed to list sessions\n");
        };
        return respondJson(req, .ok, body);
    }

    fn handleStatus(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        const body = self.cores.liveStatusJson(arena) catch {
            return respondText(req, .internal_server_error, "failed to query status\n");
        };
        return respondJson(req, .ok, body);
    }

    fn handlePushKey(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        const push = if (self.push) |*push| push else return respondText(req, .not_found, "push is off\n");
        const body = std.json.Stringify.valueAlloc(arena, .{ .key = &push.subscribers.publicKey() }, .{}) catch {
            return respondText(req, .internal_server_error, "oom\n");
        };
        return respondJson(req, .ok, body);
    }

    fn handleDirs(self: *App, arena: Allocator, req: *http.Server.Request, query_raw: []const u8) void {
        const raw = (queryParam(arena, query_raw, "path") catch null) orelse "";
        const body = listDirsJson(arena, self.io, self.env, raw) catch {
            return respondText(req, .internal_server_error, "failed to list directories\n");
        };
        return respondJson(req, .ok, body);
    }

    fn handleSearch(self: *App, arena: Allocator, req: *http.Server.Request, query_raw: []const u8) void {
        const raw = (queryParam(arena, query_raw, "q") catch null) orelse "";
        const body = self.searchSessionsJson(arena, raw) catch {
            return respondText(req, .internal_server_error, "failed to search sessions\n");
        };
        return respondJson(req, .ok, body);
    }

    fn handleFile(self: *App, arena: Allocator, req: *http.Server.Request, path: []const u8) void {
        if (std.mem.startsWith(u8, path, "/doc/")) {
            const dir = self.docs_dir orelse return respondText(req, .not_found, "not found\n");
            const asset = serveDiskAsset(arena, self.io, dir, path["/doc".len..]) orelse
                return respondText(req, .not_found, "not found\n");
            return respondBytes(req, .ok, asset.content, asset.content_type);
        }
        if (self.assets_dir) |dir| {
            if (serveDiskAsset(arena, self.io, dir, path)) |asset| {
                return respondBytes(req, .ok, asset.content, asset.content_type);
            }
            return respondText(req, .not_found, "not found\n");
        }
        const asset_path = if (std.mem.endsWith(u8, path, "/"))
            arena.print("{s}index.html", .{path}) catch return respondText(req, .internal_server_error, "oom\n")
        else
            path;
        if (embedded_assets.getIndex(asset_path)) |idx| {
            return respondAsset(arena, req, &embedded_assets.values()[idx]);
        }
        if (web_ui.files.len == 0) {
            return respondText(req, .not_found, "This jig has no bundled web UI. Serve one with --assets-dir DIR.\n");
        }
        respondText(req, .not_found, "not found\n");
    }

    fn handleReload(self: *App, _: Allocator, req: *http.Server.Request, _: []const u8) void {
        if (!self.canReload()) {
            return respondText(req, .service_unavailable, "cannot restart: the jig file is missing or cannot run\n");
        }
        respondBytes(req, .no_content, "", "text/plain; charset=utf-8");
        self.requestReload();
    }

    const JsonBody = struct { text: []const u8, value: std.json.Value };

    /// The JSON body of `req`. Null after a response that reports why there is none.
    fn readJson(arena: Allocator, req: *http.Server.Request) ?JsonBody {
        const text = readBody(arena, req, max_rpc_body_bytes) catch |err| {
            switch (err) {
                error.TooLarge => respondText(req, .payload_too_large, "body too large\n"),
                else => respondText(req, .bad_request, "invalid body\n"),
            }
            return null;
        };
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch {
            respondText(req, .bad_request, "invalid JSON\n");
            return null;
        };
        return .{ .text = text, .value = value };
    }

    fn handleRpc(self: *App, arena: Allocator, req: *http.Server.Request, query_raw: []const u8) void {
        const body = readJson(arena, req) orelse return;
        if (body.value != .object or body.value.object.get("method") == null) {
            return respondText(req, .bad_request, "not a request\n");
        }
        const client_id = (queryParam(arena, query_raw, "client") catch null) orelse "";
        const compact = compactJson(arena, body.text) catch {
            return respondText(req, .bad_request, "invalid JSON\n");
        };
        switch (self.bridge.send(client_id, compact)) {
            .ok => {},
            .unknown_client => return respondText(req, .conflict, "unknown client\n"),
            .write_failed => return respondText(req, .bad_gateway, "core write failed\n"),
        }
        respondBytes(req, .no_content, "", "text/plain; charset=utf-8");
    }

    fn handlePushAdd(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        self.handlePush(arena, req, false);
    }

    fn handlePushRemove(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        self.handlePush(arena, req, true);
    }

    fn handleOpen(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        const value = (readJson(arena, req) orelse return).value;
        var sid: []const u8 = "";
        var raw_cwd: []const u8 = "";
        if (value == .object) {
            if (value.object.get("session")) |raw| switch (raw) {
                .null => {},
                .string => |s| sid = s,
                else => return respondText(req, .bad_request, "invalid session\n"),
            };
            if (value.object.get("cwd")) |raw| switch (raw) {
                .null => {},
                .string => |s| raw_cwd = s,
                else => return respondText(req, .bad_request, "invalid cwd\n"),
            };
        }
        const resolved_cwd: ?[]const u8 = if (raw_cwd.len > 0)
            (resolveExistingDir(arena, self.io, self.env, raw_cwd) catch |err| switch (err) {
                error.OutOfMemory => return respondText(req, .internal_server_error, "oom\n"),
                error.InvalidDir => return respondText(req, .bad_request, "invalid directory\n"),
            })
        else
            null;
        const opened = self.cores.openSession(arena, sid, resolved_cwd) catch |err| switch (err) {
            error.NotFound => return respondText(req, .not_found, "unknown session\n"),
            error.Unavailable, error.OutOfMemory => return respondText(req, .service_unavailable, "core unavailable\n"),
        };
        var out: Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.write(.{ .session = opened }) catch return respondText(req, .internal_server_error, "encode failed\n");
        respondJson(req, .ok, out.written());
    }

    fn handlePush(
        self: *App,
        arena: Allocator,
        req: *http.Server.Request,
        remove: bool,
    ) void {
        const value = (readJson(arena, req) orelse return).value;
        const push = if (self.push) |*push| push else return respondText(req, .not_found, "push is off\n");
        const result = if (remove) blk: {
            const target = std.json.parseFromValueLeaky(struct { endpoint: []const u8 }, arena, value, .{}) catch
                return respondText(req, .bad_request, "invalid subscription\n");
            break :blk push.subscribers.remove(target.endpoint);
        } else blk: {
            const subscriber = std.json.parseFromValueLeaky(Subscribers.Subscriber, arena, value, .{}) catch
                return respondText(req, .bad_request, "invalid subscription\n");
            break :blk push.subscribers.add(subscriber);
        };
        result catch |err| switch (err) {
            error.InvalidSubscriber => return respondText(req, .bad_request, "invalid subscription\n"),
            error.TooManySubscribers => return respondText(req, .conflict, "too many subscriptions\n"),
            else => return respondText(req, .internal_server_error, "cannot save the subscription\n"),
        };
        respondBytes(req, .no_content, "", "text/plain; charset=utf-8");
    }

    fn handleUnload(self: *App, arena: Allocator, req: *http.Server.Request, _: []const u8) void {
        const value = (readJson(arena, req) orelse return).value;
        if (value != .object) return respondText(req, .bad_request, "invalid session\n");
        const raw = value.object.get("session") orelse return respondText(req, .bad_request, "missing session\n");
        const sid = switch (raw) {
            .string => |s| s,
            else => return respondText(req, .bad_request, "invalid session\n"),
        };
        if (sid.len == 0) return respondText(req, .bad_request, "missing session\n");
        self.cores.unloadSession(arena, sid, &self.bridge, Bridge.endSessionOpaque) catch |err| switch (err) {
            error.NotFound, error.NotLoaded => return respondText(req, .not_found, "session is not loaded\n"),
            error.Failed, error.OutOfMemory => {
                return respondText(req, .internal_server_error, "failed to unload session\n");
            },
        };
        respondBytes(req, .no_content, "", "text/plain; charset=utf-8");
    }

    fn handleDelete(
        self: *App,
        arena: Allocator,
        req: *http.Server.Request,
        query_raw: []const u8,
    ) void {
        const sid = (queryParam(arena, query_raw, "session") catch null) orelse "";
        if (sid.len == 0) return respondText(req, .bad_request, "missing session\n");
        self.cores.deleteSession(arena, sid) catch |err| switch (err) {
            error.NotFound => return respondText(req, .not_found, "unknown session\n"),
            error.Busy => return respondText(req, .conflict, "session is active\n"),
            error.Failed, error.OutOfMemory => {
                return respondText(req, .internal_server_error, "failed to delete session\n");
            },
        };
        respondBytes(req, .no_content, "", "text/plain; charset=utf-8");
    }

    fn searchSessionsJson(self: *App, arena: Allocator, query: []const u8) ![]const u8 {
        const max_search_results = 50;
        const matches: []const session_dirs.SearchMatch = if (self.cores.sessions_root) |root|
            try session_dirs.search(self.gpa, arena, self.io, root, query, max_search_results)
        else
            &.{};
        var out: Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.write(matches);
        return out.written();
    }

    /// Connects a page to a core over a WebSocket. Each text message holds one
    /// protocol message, or one `{"event":...}` object from this server.
    fn handleConnect(
        self: *App,
        arena: Allocator,
        req: *http.Server.Request,
        query_raw: []const u8,
        stream: Io.net.Stream,
    ) void {
        const conn = ws.Conn.accept(self.gpa, self.io, stream, req, wire.max_line_bytes) catch |err| {
            if (err == error.InvalidHandshake) respondText(req, .bad_request, "not a WebSocket request\n");
            return;
        };
        defer conn.deinit();

        const sid = (queryParam(arena, query_raw, "session") catch null) orelse "";
        const client = self.connectEventsClient(arena, sid) catch |err| return self.servePage(conn, .{
            .refused = switch (err) {
                error.NotFound, error.NoActiveSession => .unknown_session,
                error.Unavailable => .unavailable,
            },
        });
        defer self.bridge.disconnect(client);
        self.status.add(client);

        const attach = (queryParam(arena, query_raw, "attach") catch null) orelse "";
        if (sid.len > 0 and attach.len > 0) {
            const raw_limit = (queryParam(arena, query_raw, "limit") catch null) orelse "";
            const limit = std.fmt.parseInt(u32, raw_limit, 10) catch 0;
            self.bootstrapClient(
                arena,
                client.tokenSlice(),
                sid,
                attach,
                if (limit > 0) limit else null,
            ) catch |err| return self.servePage(conn, .{ .refused = switch (err) {
                error.InvalidAttach => .invalid_attach,
                error.Unavailable => .unavailable,
            } });
        }
        self.servePage(conn, .{ .client = client });
    }

    const Refusal = enum(u16) {
        invalid_attach = 4400,
        unknown_session = 4404,
        unavailable = 4503,
    };

    const Served = union(enum) {
        client: *Bridge.Client,
        refused: Refusal,
    };

    /// Serves `conn` until a side closes it. A refused page only receives the
    /// close code.
    fn servePage(self: *App, conn: *ws.Conn, served: Served) void {
        var left: Io.Event = .unset;
        const maybe_client = switch (served) {
            .client => |client| client,
            .refused => null,
        };
        var reader = self.io.concurrent(readPage, .{ self.io, conn, maybe_client, &left }) catch return;
        defer reader.cancel(self.io);
        defer conn.shutdown();

        switch (served) {
            .client => |client| {
                self.writePage(conn, client) catch return;
                conn.writeClose(.going_away, "") catch return;
            },
            .refused => |refusal| conn.writeClose(@fromBackingInt(@backingInt(refusal)), "") catch return,
        }
        left.waitTimeout(self.io, .{ .duration = .{ .raw = close_wait, .clock = .awake } }) catch return;
    }

    /// Sends each message from the page to the core of `maybe_client`, in order.
    fn readPage(io: Io, conn: *ws.Conn, maybe_client: ?*Bridge.Client, left: *Io.Event) void {
        defer left.set(io);
        defer if (maybe_client) |client| client.closeQueue();
        while (true) {
            var message = conn.readMessage() catch return;
            defer message.deinit(conn.gpa);
            switch (message) {
                .text => |text| {
                    std.mem.replaceScalar(u8, text, '\n', ' ');
                    if (maybe_client) |client| _ = client.writeLine(text);
                },
                .binary => {},
                .close, .closed => return,
            }
        }
    }

    /// Sends the events of `client` to the page until its queue closes.
    fn writePage(self: *App, conn: *ws.Conn, client: *Bridge.Client) !void {
        while (true) switch (client.popTimeout(heartbeat_ms)) {
            .timeout => try conn.writePing(""),
            .closed => return,
            .event => |event| {
                defer event.deinit(self.gpa);
                switch (event) {
                    .hello => {},
                    .message => |line| try conn.writeText(line),
                    .status => |status| {
                        const text = try self.gpa.print("{{\"event\":\"status\",\"data\":{s}}}", .{status});
                        defer self.gpa.free(text);
                        try conn.writeText(text);
                    },
                    .reload => try conn.writeText("{\"event\":\"reload\"}"),
                    .end => try conn.writeText("{\"event\":\"end\"}"),
                }
            },
        };
    }

    fn handleEvents(
        self: *App,
        arena: Allocator,
        req: *http.Server.Request,
        query_raw: []const u8,
        _: Io.net.Stream,
    ) void {
        const sid = (queryParam(arena, query_raw, "session") catch null) orelse "";
        const attach = (queryParam(arena, query_raw, "attach") catch null) orelse "";
        const do_bootstrap = sid.len > 0 and attach.len > 0;
        const limit_param: ?u32 = blk: {
            const raw = (queryParam(arena, query_raw, "limit") catch null) orelse break :blk null;
            const parsed = std.fmt.parseInt(u32, raw, 10) catch break :blk null;
            break :blk if (parsed > 0) parsed else null;
        };

        const client = self.connectEventsClient(arena, sid) catch |err| switch (err) {
            error.NotFound => return respondText(req, .not_found, "unknown session\n"),
            error.NoActiveSession => return respondText(req, .not_found, "no active session\n"),
            error.Unavailable => return respondText(req, .service_unavailable, "core unavailable\n"),
        };
        defer self.bridge.disconnect(client);
        self.status.add(client);

        if (do_bootstrap) {
            self.bootstrapClient(arena, client.tokenSlice(), sid, attach, limit_param) catch |err| switch (err) {
                error.InvalidAttach => return respondText(req, .bad_request, "invalid attach\n"),
                error.Unavailable => return respondText(req, .service_unavailable, "core unavailable\n"),
            };
        }

        const use_gzip = acceptsGzip(req);
        const headers = [_]http.Header{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "content-encoding", .value = "gzip" },
            .{ .name = "vary", .value = "accept-encoding" },
        };

        var stream_buf: [16 * 1024]u8 = undefined;
        var body = req.respondStreaming(&stream_buf, .{
            .respond_options = .{
                .status = .ok,
                .keep_alive = false,
                .transfer_encoding = .none,
                .extra_headers = headers[0..if (use_gzip) 4 else 2],
            },
        }) catch return;
        self.streamEvents(arena, client, &body, use_gzip);
    }

    fn streamEvents(
        self: *App,
        arena: Allocator,
        client: *Bridge.Client,
        body: *http.BodyWriter,
        use_gzip: bool,
    ) void {
        const gz_state: ?*GzipStream = if (use_gzip)
            initGzipStream(self.gpa, &body.writer) catch return
        else
            null;
        defer if (gz_state) |gz| self.gpa.destroy(gz);
        const out: *Io.Writer = if (gz_state) |gz| &gz.comp.writer else &body.writer;

        const hello_line = arena.print("retry: 500\n\nevent: hello\ndata: {{\"client\":\"{s}\"}}\n\n", .{
            client.tokenSlice(),
        }) catch return;
        out.writeAll(hello_line) catch return;
        flushSse(body, gz_state) catch return;

        while (true) {
            switch (client.popTimeout(heartbeat_ms)) {
                .timeout => {
                    out.writeAll(": \n\n") catch return;
                    flushSse(body, gz_state) catch return;
                },
                .closed => {
                    if (gz_state) |gz| {
                        gz.comp.finish() catch return;
                        body.writer.flush() catch return;
                        body.flush() catch return;
                    }
                    return;
                },
                .event => |first| {
                    var batch_bytes: usize = 0;
                    var batch_count: usize = 0;
                    var next: ?Bridge.Event = first;
                    while (next) |cur| {
                        defer cur.deinit(self.gpa);
                        batch_bytes += writeSseEvent(out, cur) catch return;
                        batch_count += 1;
                        if (batch_count >= max_sse_batch_events or batch_bytes >= max_sse_batch_bytes) break;
                        next = client.tryPop();
                    }
                    flushSse(body, gz_state) catch return;
                },
            }
        }
    }

    fn bootstrapClient(
        self: *App,
        arena: Allocator,
        client_token: []const u8,
        sid: []const u8,
        attach: []const u8,
        limit: ?u32,
    ) error{ InvalidAttach, Unavailable }!void {
        const params = std.json.parseFromSliceLeaky(std.json.Value, arena, attach, .{}) catch
            return error.InvalidAttach;
        if (params != .object) return error.InvalidAttach;
        const attach_json = std.json.Stringify.valueAlloc(
            arena,
            .{ .id = @as(u32, 1), .method = "attach", .params = params },
            .{},
        ) catch return error.Unavailable;
        if (self.bridge.send(client_token, attach_json) != .ok) return error.Unavailable;

        const sub_json = std.json.Stringify.valueAlloc(
            arena,
            .{ .id = @as(u32, 2), .method = "subscribe", .params = .{ .agent = sid } },
            .{},
        ) catch return error.Unavailable;
        if (self.bridge.send(client_token, sub_json) != .ok) return error.Unavailable;

        const rep_json = std.json.Stringify.valueAlloc(
            arena,
            .{ .id = @as(u32, 3), .method = "replay", .params = .{ .agent = sid, .limit = limit } },
            .{ .emit_null_optional_fields = false },
        ) catch return error.Unavailable;
        if (self.bridge.send(client_token, rep_json) != .ok) return error.Unavailable;
    }

    fn connectEventsClient(
        self: *App,
        arena: Allocator,
        sid: []const u8,
    ) error{ NotFound, NoActiveSession, Unavailable }!*Bridge.Client {
        if (self.cores.resolveTarget(arena, sid)) |maybe_target| {
            const target = maybe_target orelse return error.NoActiveSession;
            if (self.bridge.connect(sid, target)) |client| return client else |err| {
                if (err == error.Stopping) return error.Unavailable;
            }
        } else |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.OutOfMemory => return error.Unavailable,
            error.Unavailable => {},
        }
        if (sid.len == 0) return error.Unavailable;

        const opened = self.cores.openSession(arena, sid, null) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.Unavailable, error.OutOfMemory => return error.Unavailable,
        } orelse return error.NoActiveSession;
        const retry_target = (self.cores.resolveTarget(arena, opened) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.Unavailable, error.OutOfMemory => return error.Unavailable,
        }) orelse return error.NoActiveSession;
        return self.bridge.connect(opened, retry_target) catch return error.Unavailable;
    }
};

fn expandHome(arena: Allocator, env: *const std.process.Environ.Map, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, raw, "~")) {
        return env.get("HOME") orelse raw;
    }
    if (std.mem.startsWith(u8, raw, "~/")) {
        const home = env.get("HOME") orelse return raw;
        return Io.Dir.path.join(arena, &.{ home, raw[2..] });
    }
    return raw;
}

fn resolveExistingDir(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    raw: []const u8,
) error{ OutOfMemory, InvalidDir }![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidDir;
    const expanded = try expandHome(arena, env, trimmed);
    var dir = Io.Dir.cwd().openDir(io, expanded, .{}) catch return error.InvalidDir;
    defer dir.close(io);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = dir.realPath(io, &real_buf) catch return error.InvalidDir;
    return arena.dupe(u8, real_buf[0..real_len]);
}

fn listDirsJson(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    raw: []const u8,
) ![]const u8 {
    const max_dir_entries = 64;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const home = env.get("HOME") orelse "/";

    const parent_raw, const prefix = splitDirQuery: {
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "~")) {
            break :splitDirQuery .{ home, "" };
        }
        const expanded = try expandHome(arena, env, trimmed);
        if (!Io.Dir.path.isAbsolute(expanded)) break :splitDirQuery .{ "", "" };
        if (expanded[expanded.len - 1] == '/') {
            const p = std.mem.trimEnd(u8, expanded, "/");
            break :splitDirQuery .{ if (p.len == 0) "/" else p, "" };
        }
        const p = Io.Dir.path.dirname(expanded) orelse "/";
        const base = Io.Dir.path.basename(expanded);
        break :splitDirQuery .{ p, base };
    };

    var matches: std.ArrayList([]const u8) = .empty;
    if (parent_raw.len > 0) {
        if (Io.Dir.cwd().openDir(io, parent_raw, .{ .iterate = true })) |dir_handle| {
            var dir = dir_handle;
            defer dir.close(io);
            const show_hidden = prefix.len > 0 and prefix[0] == '.';
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (!show_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
                if (!std.ascii.startsWithIgnoreCase(entry.name, prefix)) continue;
                const is_dir = switch (entry.kind) {
                    .directory => true,
                    .sym_link => blk: {
                        const st = dir.statFile(io, entry.name, .{}) catch break :blk false;
                        break :blk st.kind == .directory;
                    },
                    else => false,
                };
                if (!is_dir) continue;
                try matches.append(arena, try Io.Dir.path.join(arena, &.{ parent_raw, entry.name }));
            }
        } else |_| {}
    }

    std.sort.heap([]const u8, matches.items, {}, dirNameLess);
    const limited = matches.items[0..@min(matches.items.len, max_dir_entries)];
    var out: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.write(limited);
    return out.written();
}

fn dirNameLess(_: void, a: []const u8, b: []const u8) bool {
    const order = std.ascii.orderIgnoreCase(a, b);
    if (order != .eq) return order == .lt;
    return std.mem.order(u8, a, b) == .lt;
}

const GzipStream = struct {
    const Slot = Io.Writer.Error!std.compress.flate.Compress;

    slot: Slot,
    comp: *std.compress.flate.Compress,
    buf: [std.compress.flate.max_window_len]u8,
};

noinline fn initGzipSlot(slot: *GzipStream.Slot, target: *Io.Writer, buf: []u8) void {
    slot.* = .init(target, buf, .gzip, .fastest);
}

noinline fn unwrapGzipSlot(slot: *GzipStream.Slot) Io.Writer.Error!*std.compress.flate.Compress {
    return if (slot.*) |*comp| comp else |err| err;
}

/// Starts a gzip stream for SSE responses, separating `flate.Compress.init`
/// and error-union unwrapping into `noinline` frames to keep caller stacks small.
fn initGzipStream(gpa: Allocator, target: *Io.Writer) !*GzipStream {
    comptime workaround.recheckAfter(
        "0.17.1",
        "std.compress.flate.Compress.init copies ~225 KiB through the stack in debug builds",
    );
    const gz = try gpa.create(GzipStream);
    errdefer gpa.destroy(gz);
    initGzipSlot(&gz.slot, target, &gz.buf);
    gz.comp = try unwrapGzipSlot(&gz.slot);
    return gz;
}

fn flushSse(body: *http.BodyWriter, gz_state: ?*GzipStream) !void {
    if (gz_state) |gz| try gz.comp.writer.flush();
    try body.writer.flush();
    try body.flush();
}

fn writeSseEvent(writer: *Io.Writer, ev: Bridge.Event) !usize {
    const suffix = "\n\n";
    switch (ev) {
        .hello => |data| {
            const prefix = "event: hello\ndata: ";
            try writer.writeAll(prefix);
            try writer.writeAll(data);
            try writer.writeAll(suffix);
            return prefix.len + data.len + suffix.len;
        },
        .message => |data| {
            const prefix = "data: ";
            try writer.writeAll(prefix);
            try writer.writeAll(data);
            try writer.writeAll(suffix);
            return prefix.len + data.len + suffix.len;
        },
        .status => |data| {
            const prefix = "event: status\ndata: ";
            try writer.writeAll(prefix);
            try writer.writeAll(data);
            try writer.writeAll(suffix);
            return prefix.len + data.len + suffix.len;
        },
        .reload => {
            const frame = "event: reload\ndata: {}\n\n";
            try writer.writeAll(frame);
            return frame.len;
        },
        .end => {
            const frame = "event: end\ndata: {}\n\n";
            try writer.writeAll(frame);
            return frame.len;
        },
    }
}

fn acceptsGzipHeader(value: []const u8) bool {
    var items = std.mem.splitScalar(u8, value, ',');
    while (items.next()) |raw_item| {
        const item = std.mem.trim(u8, raw_item, " \t");
        var parts = std.mem.splitScalar(u8, item, ';');
        const coding = std.mem.trim(u8, parts.first(), " \t");
        if (!std.ascii.eqlIgnoreCase(coding, "gzip")) continue;
        var allowed = true;
        while (parts.next()) |raw_param| {
            const param = std.mem.trim(u8, raw_param, " \t");
            const eq = std.mem.findScalar(u8, param, '=') orelse continue;
            const key = std.mem.trim(u8, param[0..eq], " \t");
            if (!std.ascii.eqlIgnoreCase(key, "q")) continue;
            const qval = std.mem.trim(u8, param[eq + 1 ..], " \t");
            if (std.fmt.parseFloat(f32, qval)) |q| {
                if (!(q > 0)) allowed = false;
            } else |_| {
                allowed = false;
            }
        }
        if (allowed) return true;
    }
    return false;
}

fn acceptsGzip(req: *const http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |hdr| {
        if (!std.ascii.eqlIgnoreCase(hdr.name, "accept-encoding")) continue;
        if (acceptsGzipHeader(hdr.value)) return true;
    }
    return false;
}

fn etagHeaderMatches(value: []const u8, etag: []const u8) bool {
    var tags = std.mem.splitScalar(u8, value, ',');
    while (tags.next()) |raw| {
        var tag = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, tag, "*")) return true;
        if (std.mem.startsWith(u8, tag, "W/")) tag = tag[2..];
        if (std.mem.eql(u8, tag, etag)) return true;
    }
    return false;
}

fn etagMatches(req: *const http.Server.Request, etag: []const u8) bool {
    if (etag.len == 0) return false;
    var it = req.iterateHeaders();
    while (it.next()) |hdr| {
        if (!std.ascii.eqlIgnoreCase(hdr.name, "if-none-match")) continue;
        if (etagHeaderMatches(hdr.value, etag)) return true;
    }
    return false;
}

fn gunzip(arena: Allocator, compressed: []const u8) ![]u8 {
    var src: Io.Reader = .fixed(compressed);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&src, .gzip, window);
    return decompress.reader.allocRemaining(arena, .unlimited);
}

fn respondAsset(arena: Allocator, req: *http.Server.Request, asset: *const EmbeddedAsset) void {
    const use_gzip = acceptsGzip(req);
    const active_etag = if (use_gzip) asset.gzip_etag else asset.etag;
    if (etagMatches(req, active_etag)) {
        const headers = [_]http.Header{
            .{ .name = "etag", .value = active_etag },
            .{ .name = "cache-control", .value = asset_cache_control },
            .{ .name = "vary", .value = "Accept-Encoding" },
        };
        req.respond("", .{ .status = .not_modified, .extra_headers = &headers }) catch {}; // ziglint-ignore: Z026
        return;
    }
    const body = if (use_gzip) asset.gzip else gunzip(arena, asset.gzip) catch {
        return respondText(req, .internal_server_error, "failed to decompress asset\n");
    };
    const headers = [_]http.Header{
        .{ .name = "content-type", .value = asset.content_type },
        .{ .name = "cache-control", .value = asset_cache_control },
        .{ .name = "etag", .value = active_etag },
        .{ .name = "vary", .value = "Accept-Encoding" },
        .{ .name = "content-encoding", .value = "gzip" },
    };
    const header_count: usize = if (use_gzip) headers.len else headers.len - 1;
    req.respond(body, .{ .status = .ok, .extra_headers = headers[0..header_count] }) catch {}; // ziglint-ignore: Z026
}

fn respondBytes(req: *http.Server.Request, status: http.Status, body: []const u8, content_type: []const u8) void {
    const headers = [_]http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = "no-store" },
    };
    req.respond(body, .{ .status = status, .extra_headers = &headers }) catch {}; // ziglint-ignore: Z026
}

fn respondText(req: *http.Server.Request, status: http.Status, body: []const u8) void {
    respondBytes(req, status, body, "text/plain; charset=utf-8");
}

fn respondJson(req: *http.Server.Request, status: http.Status, body: []const u8) void {
    respondBytes(req, status, body, "application/json; charset=utf-8");
}

fn readBody(arena: Allocator, req: *http.Server.Request, max_bytes: usize) ![]u8 {
    if (req.head.content_length) |len| {
        if (len > max_bytes) return error.TooLarge;
    }
    var buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&buf);
    var out: Io.Writer.Allocating = .init(arena);
    var remaining: usize = max_bytes + 1;
    var chunk: [4096]u8 = undefined;
    while (remaining > 0) {
        const cap = @min(chunk.len, remaining);
        const n = reader.readSliceShort(chunk[0..cap]) catch return error.ReadFailed;
        if (n == 0) break;
        try out.writer.writeAll(chunk[0..n]);
        remaining -= n;
        if (out.written().len > max_bytes) return error.TooLarge;
    }
    return out.written();
}

/// Ensures a JSON payload contains no raw newlines before writing to line-framed protocol sockets.
fn compactJson(arena: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.findAny(u8, raw, "\r\n") == null) return raw;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, raw, .{});
    var out: Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.write(parsed.value);
    return out.written();
}

fn serveDiskAsset(arena: Allocator, io: Io, assets_dir: []const u8, path: []const u8) ?DiskAsset {
    const decoded = percentDecode(arena, path) catch return null;
    const rel = std.mem.trimStart(u8, decoded, "/");
    const name = if (rel.len == 0 or std.mem.endsWith(u8, rel, "/"))
        arena.print("{s}index.html", .{rel}) catch return null
    else
        rel;

    const real_root = Io.Dir.cwd().realPathFileAlloc(io, assets_dir, arena) catch return null;
    const candidate = Io.Dir.path.join(arena, &.{ real_root, name }) catch return null;
    const real_file = Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch return null;
    if (!isInsideDir(real_root, real_file)) return null;

    const data = Io.Dir.cwd().readFileAlloc(io, real_file, arena, .limited(16 * 1024 * 1024)) catch return null;
    return .{ .content = data, .content_type = contentType(real_file) };
}

fn isInsideDir(dir: []const u8, file: []const u8) bool {
    if (file.len <= dir.len or !std.mem.startsWith(u8, file, dir)) return false;
    return file[dir.len] == '/';
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn queryParam(arena: Allocator, query: []const u8, wanted: []const u8) Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const key = try percentDecode(arena, pair[0..eq]);
        if (std.mem.eql(u8, key, wanted)) {
            return try percentDecode(arena, pair[eq + 1 ..]);
        }
    }
    return null;
}

fn percentDecode(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '+') {
            try out.append(arena, ' ');
            i += 1;
        } else if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexDigit(input[i + 1]);
            const lo = hexDigit(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(arena, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
            try out.append(arena, input[i]);
            i += 1;
        } else {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.items;
}

fn hexDigit(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn writeStdout(io: Io, text: []const u8) void {
    var buf: [512]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    // ziglint-ignore: Z026
    out.interface.writeAll(text) catch {};
    // ziglint-ignore: Z026
    out.interface.flush() catch {};
}

fn reportErr(comptime fmt: []const u8, io: Io, args: anytype) void {
    var buf: [512]u8 = undefined;
    var err_out = Io.File.stderr().writerStreaming(io, &buf);
    // ziglint-ignore: Z026
    err_out.interface.print(fmt, args) catch {};
    // ziglint-ignore: Z026
    err_out.interface.flush() catch {};
}

fn reportParseError(io: Io, name: []const u8, err: ParseError, bad_arg: []const u8) void {
    switch (err) {
        error.MissingValue => reportErr("jig {s}: option requires a value\n", io, .{name}),
        error.InvalidPort => reportErr("jig {s}: invalid port: {s}\n", io, .{ name, bad_arg }),
        error.UnknownFlag => reportErr("jig {s}: unknown option: {s}\n", io, .{ name, bad_arg }),
        error.InvalidAttachTarget => {
            reportErr("jig {s}: --attach requires a session ID or unix://PATH: {s}\n", io, .{ name, bad_arg });
        },
        error.CoreArgsWithAttach => {
            reportErr("jig {s}: core arguments cannot be used with --attach\n", io, .{name});
        },
        error.OutOfMemory => reportErr("jig {s}: out of memory\n", io, .{name}),
    }
}

comptime {
    _ = Cores;
    _ = Bridge;
}

const testing = std.testing;

test "web: parseArgs handles attach targets, token-file, core args, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: []const u8 = "";

    const def = try parseArgs(arena, &.{}, &bad);
    try testing.expectEqual(@as(u16, 7419), def.port);
    try testing.expect(def.attach == null);

    const opts = try parseArgs(
        arena,
        &.{ "--port", "0", "--token-file", "/tmp/t", "--", "--model", "fake" },
        &bad,
    );
    try testing.expectEqual(@as(u16, 0), opts.port);
    try testing.expectEqualStrings("/tmp/t", opts.token_file.?);
    try testing.expectEqual(@as(usize, 2), opts.core_args.len);
    try testing.expectEqualStrings("--model", opts.core_args[0]);

    const sid = try parseArgs(arena, &.{ "--attach", "20261202T181451-33ef0219" }, &bad);
    try testing.expectEqualStrings("20261202T181451-33ef0219", sid.attach.?.session);

    const sock = try parseArgs(arena, &.{ "--attach", "unix:///tmp/sock" }, &bad);
    try testing.expectEqualStrings("/tmp/sock", sock.attach.?.unix);

    try testing.expectError(
        error.CoreArgsWithAttach,
        parseArgs(arena, &.{ "--attach", "s1", "--", "--no-init" }, &bad),
    );
    try testing.expectError(error.InvalidAttachTarget, parseArgs(arena, &.{ "--attach", "../bad" }, &bad));
    try testing.expectError(error.InvalidAttachTarget, parseArgs(arena, &.{ "--attach", "unix://rel" }, &bad));
    try testing.expectError(error.InvalidAttachTarget, parseArgs(arena, &.{ "--attach", "fd://3" }, &bad));
    try testing.expectError(error.InvalidPort, parseArgs(arena, &.{ "--port", "nope" }, &bad));
    try testing.expectError(error.UnknownFlag, parseArgs(arena, &.{"--hub"}, &bad));
    try testing.expectError(error.UnknownFlag, parseArgs(arena, &.{"--background"}, &bad));
}

test "web: loadToken creates private file and reuses existing value" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const token_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "state", "web-token" });

    const first = try loadToken(arena, io, token_path);
    try testing.expect(first.len >= 16);
    const stat = try Io.Dir.cwd().statFile(io, token_path, .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode())) & 0o777);

    const second = try loadToken(arena, io, token_path);
    try testing.expectEqualStrings(first, second);
}

test "web: embedded assets include every file of the UI build" {
    if (web_ui.files.len == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const index = try gunzip(arena, embedded_assets.get("/index.html").?.gzip);
    try testing.expect(std.mem.find(u8, index, "<script") != null);
    const app_js = try gunzip(arena, embedded_assets.get("/app.js").?.gzip);
    try testing.expect(std.mem.find(u8, app_js, "EventSource") != null);
    try testing.expect(embedded_assets.get("/vendor/highlight.min.js") != null);
    try testing.expect(embedded_assets.get("/vendor/zig.min.js") != null);
    try testing.expect(embedded_assets.get("/markdown.wasm") != null);
    try testing.expect(embedded_assets.get("/vendor/../web.zig") == null);
}

test "web: built jig web serves default mode, auth checks, SSE, and in-place reload" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exe = try helpers.builtJig(arena, io);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const root = tmp.path();
    const rt = try Io.Dir.path.join(arena, &.{ root, "rt" });
    try Io.Dir.cwd().createDirPath(io, rt);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", root);
    try env.put("TMPDIR", rt);
    try env.put("XDG_RUNTIME_DIR", rt);
    try env.put("XDG_STATE_HOME", try Io.Dir.path.join(arena, &.{ root, "state" }));
    try env.put("XDG_CONFIG_HOME", try Io.Dir.path.join(arena, &.{ root, "config" }));

    const argv = [_][]const u8{
        exe, "web", "--port", "0", "--", "--no-init", "--model", "fake",
    };
    var proc = try std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer proc.kill(io);

    const stdout = proc.stdout.?;
    var line_buf: [512]u8 = undefined;
    var reader = stdout.readerStreaming(io, &line_buf);
    var line: Io.Writer.Allocating = .init(arena);
    _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(512));
    _ = try reader.interface.takeByte();
    const url = std.mem.trim(u8, line.written(), "\r\n");

    const prefix = "http://127.0.0.1:";
    try testing.expectStringStartsWith(url, prefix);
    const after_prefix = url[prefix.len..];
    const slash = std.mem.findScalar(u8, after_prefix, '/').?;
    const port = try std.fmt.parseInt(u16, after_prefix[0..slash], 10);
    const tok_prefix = "/?token=";
    try testing.expectStringStartsWith(after_prefix[slash..], tok_prefix);
    const token = after_prefix[slash + tok_prefix.len ..];

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const push_path = try arena.print("/push?token={s}", .{token});
    const push_key = try rawHttp(arena, io, port, "GET", push_path, host, "");
    try testing.expectEqual(@as(u16, 200), push_key.status);
    try testing.expectStringStartsWith(push_key.body, "{\"key\":\"B");
    try testing.expectEqual(@as(u16, 403), (try rawHttp(arena, io, port, "GET", "/push", host, "")).status);
    const subscription =
        \\{"endpoint":"https://push.example/one","auth":"BTBZMqHH6r4Tts7J_aSIgg","page":"https://jig.example/",
        \\"p256dh":"BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"}
    ;
    const push_file = try Io.Dir.path.join(arena, &.{ root, "state", "jig", "web-push.json" });
    const push_added = try rawHttp(arena, io, port, "POST", push_path, host, subscription);
    try testing.expectEqual(@as(u16, 204), push_added.status);
    const push_saved = try Io.Dir.cwd().readFileAlloc(io, push_file, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, push_saved, "https://push.example/one") != null);
    const push_bad = try rawHttp(arena, io, port, "POST", push_path, host, "{\"endpoint\":\"http://x\"}");
    try testing.expectEqual(@as(u16, 400), push_bad.status);
    const remove_path = try arena.print("/push/remove?token={s}", .{token});
    const push_removed = try rawHttp(
        arena,
        io,
        port,
        "POST",
        remove_path,
        host,
        "{\"endpoint\":\"https://push.example/one\"}",
    );
    try testing.expectEqual(@as(u16, 204), push_removed.status);
    const push_left = try Io.Dir.cwd().readFileAlloc(io, push_file, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, push_left, "push.example") == null);

    const bad_host = try rawHttp(arena, io, port, "GET", "/", "attacker.example", "");
    try testing.expectEqual(@as(u16, 403), bad_host.status);
    const bad_tok = try rawHttp(arena, io, port, "GET", "/status?token=wrong", host, "");
    try testing.expectEqual(@as(u16, 403), bad_tok.status);

    const index_res = try rawHttp(arena, io, port, "GET", "/", host, "");
    if (web_ui.files.len > 0) {
        try testing.expectEqual(@as(u16, 200), index_res.status);
        try testing.expect(std.mem.find(u8, index_res.body, "<script") != null);
    } else {
        try testing.expectEqual(@as(u16, 404), index_res.status);
    }

    const open_url = try arena.print("/open?token={s}", .{token});
    const open_empty = try rawHttp(arena, io, port, "POST", open_url, host, "{}");
    try testing.expectEqual(@as(u16, 200), open_empty.status);
    try testing.expect(std.mem.find(u8, open_empty.body, "\"session\":null") != null);

    try tmp.dir.createDirPath(io, "repo/.workspaces/w1");
    const repo_dir = try Io.Dir.path.join(arena, &.{ tmp.path(), "repo" });
    const ws_dir = try Io.Dir.path.join(arena, &.{ tmp.path(), "repo", ".workspaces", "w1" });

    const sessions_root = try Io.Dir.path.join(arena, &.{ root, "state", "jig", "sessions" });
    const saved_dir = try session_dirs.openDir(io, sessions_root, ws_dir);
    defer saved_dir.close(io);
    const saved_id = "20260101T000000-01020304";
    const project_json = try std.json.Stringify.valueAlloc(arena, repo_dir, .{});
    const ws_json = try std.json.Stringify.valueAlloc(arena, ws_dir, .{});
    const saved_data = try arena.print(
        "{{\"type\":\"session\",\"version\":1,\"id\":\"{s}\",\"cwd\":{s},\"time\":10}}\n" ++
            "{{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":10,\"text\":\"saved\"}}\n" ++
            "{{\"type\":\"var\",\"id\":1,\"parent\":0,\"time\":10,\"name\":\"project\",\"value\":{s}}}\n",
        .{ saved_id, ws_json, project_json },
    );
    try saved_dir.writeFile(io, .{ .sub_path = saved_id ++ ".jsonl", .data = saved_data });

    const open_new = try rawHttp(
        arena,
        io,
        port,
        "POST",
        open_url,
        host,
        try arena.print("{{\"session\":\"new\",\"cwd\":\"{s}\"}}", .{ws_dir}),
    );
    try testing.expectEqual(@as(u16, 200), open_new.status);
    const parsed_open = try std.json.parseFromSlice(std.json.Value, arena, open_new.body, .{});
    const sid = parsed_open.value.object.get("session").?.string;

    const sess_all = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/sessions?token={s}&all=1", .{token}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), sess_all.status);
    const parsed_sess = try std.json.parseFromSlice([]Cores.SessionJson, arena, sess_all.body, .{});
    var found_ws = false;
    var found_saved = false;
    for (parsed_sess.value) |entry| {
        if (std.mem.eql(u8, entry.id, sid)) {
            try testing.expectEqualStrings(ws_dir, entry.cwd);
            try testing.expect(entry.live != null);
            found_ws = true;
        }
        if (std.mem.eql(u8, entry.id, saved_id)) {
            try testing.expectEqualStrings(ws_dir, entry.cwd);
            const expected_vars = try arena.print("{{\"project\":{s}}}", .{project_json});
            try testing.expectEqualStrings(expected_vars, entry.vars.text);
            found_saved = true;
        }
    }
    try testing.expect(found_ws);
    try testing.expect(found_saved);

    const sse_addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const sse_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_stream.close(io);
    var sse_wbuf: [512]u8 = undefined;
    var sse_writer = sse_stream.writer(io, &sse_wbuf);
    try sse_writer.interface.print(
        "GET /events?token={s}&session={s} HTTP/1.1\r\nHost: {s}\r\n\r\n",
        .{ token, sid, host },
    );
    try sse_writer.interface.flush();

    var sse_rbuf: [4096]u8 = undefined;
    var sse_reader = sse_stream.reader(io, &sse_rbuf);
    const hello_data = try readSseEventData(arena, &sse_reader.interface, "hello");
    const hello_json = try std.json.parseFromSlice(std.json.Value, arena, hello_data, .{});
    const client_id = hello_json.value.object.get("client").?.string;
    try testing.expect(client_id.len >= 16);

    const rpc_url = try arena.print("/rpc?token={s}&client={s}", .{ token, client_id });
    const rpc_res = try rawHttp(arena, io, port, "POST", rpc_url, host, "{\"id\":7,\"method\":\"status\"}");
    try testing.expectEqual(@as(u16, 204), rpc_res.status);

    const status_data = try readSseEventData(arena, &sse_reader.interface, "message");
    try testing.expect(std.mem.find(u8, status_data, "\"id\":7") != null);
    try testing.expect(std.mem.find(u8, status_data, sid) != null);

    // Body larger than handleConnection's 8 KiB read_buf must not clobber query_raw.
    const padding = try arena.alloc(u8, 16 * 1024);
    @memset(padding, 'x');
    const large_rpc = try arena.print(
        "{{\"id\":8,\"method\":\"prompt_send\",\"params\":{{\"agent\":\"{s}\",\"text\":\"{s}\"}}}}",
        .{ sid, padding },
    );
    const large_res = try rawHttp(arena, io, port, "POST", rpc_url, host, large_rpc);
    try testing.expectEqual(@as(u16, 204), large_res.status);
    while (true) {
        const msg = try readSseEventData(arena, &sse_reader.interface, "message");
        if (std.mem.find(u8, msg, "\"id\":8") != null) break;
    }

    const info_before = try rawHttp(
        arena,
        io,
        port,
        "POST",
        rpc_url,
        host,
        try arena.print("{{\"id\":9,\"method\":\"status\",\"params\":{{\"agent\":\"{s}\",\"details\":true}}}}", .{sid}),
    );
    try testing.expectEqual(@as(u16, 204), info_before.status);
    const core_pid_before = pid: while (true) {
        const msg = try readSseEventData(arena, &sse_reader.interface, "message");
        if (std.mem.find(u8, msg, "\"id\":9") == null) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, msg, .{});
        break :pid parsed.value.object.get("result").?.object.get("details").?.object.get("pid").?.integer;
    };
    try testing.expect(core_pid_before > 0);

    const orig_pid = proc.id.?;
    const rel = try rawHttp(arena, io, port, "POST", try arena.print("/reload?token={s}", .{token}), host, "");
    try testing.expectEqual(@as(u16, 204), rel.status);
    _ = try readSseEventData(arena, &sse_reader.interface, "reload");

    line.clearRetainingCapacity();
    _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(512));
    _ = try reader.interface.takeByte();
    try testing.expectEqualStrings(url, std.mem.trim(u8, line.written(), "\r\n"));

    const st_after = try rawHttp(arena, io, port, "GET", try arena.print("/status?token={s}", .{token}), host, "");
    try testing.expectEqual(@as(u16, 200), st_after.status);
    try testing.expect(std.mem.find(u8, st_after.body, sid) != null);

    _ = std.c.kill(orig_pid, .HUP);
    line.clearRetainingCapacity();
    _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(512));
    _ = try reader.interface.takeByte();
    try testing.expectEqualStrings(url, std.mem.trim(u8, line.written(), "\r\n"));

    const sse_after_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_after_stream.close(io);
    var sse_after_wbuf: [512]u8 = undefined;
    var sse_after_writer = sse_after_stream.writer(io, &sse_after_wbuf);
    try sse_after_writer.interface.print(
        "GET /events?token={s}&session={s} HTTP/1.1\r\nHost: {s}\r\n\r\n",
        .{ token, sid, host },
    );
    try sse_after_writer.interface.flush();
    var sse_after_rbuf: [4096]u8 = undefined;
    var sse_after_reader = sse_after_stream.reader(io, &sse_after_rbuf);
    const hello_after = try readSseEventData(arena, &sse_after_reader.interface, "hello");
    const hello_after_json = try std.json.parseFromSlice(std.json.Value, arena, hello_after, .{});
    const client_after = hello_after_json.value.object.get("client").?.string;
    const rpc_after = try arena.print("/rpc?token={s}&client={s}", .{ token, client_after });
    const info_after = try rawHttp(
        arena,
        io,
        port,
        "POST",
        rpc_after,
        host,
        try arena.print(
            "{{\"id\":10,\"method\":\"status\",\"params\":{{\"agent\":\"{s}\",\"details\":true}}}}",
            .{sid},
        ),
    );
    try testing.expectEqual(@as(u16, 204), info_after.status);
    const core_pid_after = pid: while (true) {
        const msg = try readSseEventData(arena, &sse_after_reader.interface, "message");
        if (std.mem.find(u8, msg, "\"id\":10") == null) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, msg, .{});
        break :pid parsed.value.object.get("result").?.object.get("details").?.object.get("pid").?.integer;
    };
    try testing.expectEqual(core_pid_before, core_pid_after);

    const sess_after = try rawHttp(arena, io, port, "GET", try arena.print("/sessions?token={s}", .{token}), host, "");
    try testing.expectEqual(@as(u16, 200), sess_after.status);
    try testing.expectEqual(orig_pid, proc.id.?);

    const open_temp = try rawHttp(arena, io, port, "POST", open_url, host, "{\"session\":\"new\"}");
    try testing.expectEqual(@as(u16, 200), open_temp.status);
    const parsed_temp = try std.json.parseFromSlice(std.json.Value, arena, open_temp.body, .{});
    const temp_sid = parsed_temp.value.object.get("session").?.string;

    const del_url = try arena.print("/sessions?token={s}&session={s}", .{ token, temp_sid });
    const del_busy = try rawHttp(arena, io, port, "DELETE", del_url, host, "");
    try testing.expectEqual(@as(u16, 409), del_busy.status);

    const unload_url = try arena.print("/unload?token={s}", .{token});
    const unload_body = try arena.print("{{\"session\":\"{s}\"}}", .{temp_sid});
    const unload_res = try rawHttp(arena, io, port, "POST", unload_url, host, unload_body);
    try testing.expectEqual(@as(u16, 204), unload_res.status);
    const unload_again = try rawHttp(arena, io, port, "POST", unload_url, host, unload_body);
    try testing.expectEqual(@as(u16, 404), unload_again.status);

    var ext_proc = try std.process.spawn(io, .{
        .argv = &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer ext_proc.kill(io);
    const runtime_parent = try runtime.runtimeParent(arena, io, &env);
    var ext_sid: ?[]const u8 = null;
    const ext_deadline = Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (Io.Clock.awake.now(io).toMilliseconds() < ext_deadline) {
        const cores = runtime.liveCores(arena, io, runtime_parent) catch &.{};
        for (cores) |core| {
            if (!std.mem.eql(u8, core.id, sid) and Cores.socketAccepts(io, core.socket)) {
                ext_sid = try arena.dupe(u8, core.id);
                break;
            }
        }
        if (ext_sid != null) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(ext_sid != null);
    const unload_ext = try rawHttp(
        arena,
        io,
        port,
        "POST",
        unload_url,
        host,
        try arena.print("{{\"session\":\"{s}\"}}", .{ext_sid.?}),
    );
    try testing.expectEqual(@as(u16, 204), unload_ext.status);
    _ = try ext_proc.wait(io);

    const unload_ws = try rawHttp(
        arena,
        io,
        port,
        "POST",
        unload_url,
        host,
        try arena.print("{{\"session\":\"{s}\"}}", .{sid}),
    );
    try testing.expectEqual(@as(u16, 204), unload_ws.status);
    try Io.Dir.cwd().deleteTree(io, ws_dir);

    const reopen_deleted = try rawHttp(
        arena,
        io,
        port,
        "POST",
        open_url,
        host,
        try arena.print("{{\"session\":\"{s}\"}}", .{sid}),
    );
    try testing.expectEqual(@as(u16, 200), reopen_deleted.status);
    const sess_moved = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/sessions?token={s}&all=1", .{token}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), sess_moved.status);
    const parsed_moved = try std.json.parseFromSlice([]Cores.SessionJson, arena, sess_moved.body, .{});
    var found_moved = false;
    for (parsed_moved.value) |entry| {
        if (std.mem.eql(u8, entry.id, sid)) {
            try testing.expect(session_dirs.dirExists(io, entry.cwd));
            try testing.expect(!std.mem.eql(u8, ws_dir, entry.cwd));
            try testing.expect(entry.live != null);
            found_moved = true;
        }
    }
    try testing.expect(found_moved);
}

test "web: parseDocsArgs joins the topic words and reads the port" {
    var bad_arg: []const u8 = "";
    const plain = try parseDocsArgs(testing.allocator, &.{ "key", "syntax" }, &bad_arg);
    defer testing.allocator.free(plain.topic);
    try testing.expectEqualStrings("key syntax", plain.topic);
    try testing.expectEqual(@as(u16, 0), plain.port);

    const pinned = try parseDocsArgs(testing.allocator, &.{ "sandbox", "--port", "9000" }, &bad_arg);
    defer testing.allocator.free(pinned.topic);
    try testing.expectEqualStrings("sandbox", pinned.topic);
    try testing.expectEqual(@as(u16, 9000), pinned.port);

    const eq_port = try parseDocsArgs(testing.allocator, &.{ "--port=9001", "--", "--attach" }, &bad_arg);
    defer testing.allocator.free(eq_port.topic);
    try testing.expectEqualStrings("--attach", eq_port.topic);
    try testing.expectEqual(@as(u16, 9001), eq_port.port);

    try testing.expectError(error.UnknownFlag, parseDocsArgs(testing.allocator, &.{"--bogus"}, &bad_arg));
    try testing.expectEqualStrings("--bogus", bad_arg);
}

test "web: built jig docs opens the docs page for a topic and serves the installed docs" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exe = try helpers.builtJig(arena, io);
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    var env = try tmp.env(arena);
    const opened = try Io.Dir.path.join(arena, &.{ tmp.path(), "opened" });
    const browser_script = try Io.Dir.path.join(arena, &.{ tmp.path(), "browser" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = browser_script,
        .data = try arena.print("#!/bin/sh\nprintf '%s' \"$1\" > '{s}'\n", .{opened}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try env.put("BROWSER", browser_script);

    var proc = try std.process.spawn(io, .{
        .argv = &.{ exe, "docs", "key", "syntax" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer proc.kill(io);

    if (web_ui.files.len == 0) {
        const term = try proc.wait(io);
        try testing.expectEqual(@as(u8, 1), term.exited);
        return;
    }

    var line_buf: [512]u8 = undefined;
    var reader = proc.stdout.?.readerStreaming(io, &line_buf);
    var line: Io.Writer.Allocating = .init(arena);
    _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(512));
    const url = std.mem.trim(u8, line.written(), "\r\n");
    const prefix = "http://127.0.0.1:";
    try testing.expectStringStartsWith(url, prefix);
    const slash = std.mem.findScalar(u8, url[prefix.len..], '/').?;
    const port = try std.fmt.parseInt(u16, url[prefix.len..][0..slash], 10);
    try testing.expectEqualStrings("/docs.html?q=key%20syntax", url[prefix.len + slash ..]);

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const page = try rawHttp(arena, io, port, "GET", "/docs.html", host, "");
    try testing.expectEqual(@as(u16, 200), page.status);
    const index = try rawHttp(arena, io, port, "GET", "/doc/index.md", host, "");
    try testing.expectEqual(@as(u16, 200), index.status);
    try testing.expectStringStartsWith(index.body, "# Jig documentation");

    const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(10));
    while (true) {
        if (Io.Dir.cwd().readFileAlloc(io, opened, arena, .limited(512))) |text| {
            if (text.len > 0) {
                try testing.expectEqualStrings(url, text);
                break;
            }
        } else |_| {}
        if (Io.Timestamp.now(io, .awake).durationTo(deadline).nanoseconds <= 0) return error.Timeout;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

test "web: --attach connects by session ID and exits when core stops" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exe = try helpers.builtJig(arena, io);

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const root = tmp.path();
    const rt = try Io.Dir.path.join(arena, &.{ root, "rt" });
    try Io.Dir.cwd().createDirPath(io, rt);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", root);
    try env.put("TMPDIR", rt);
    try env.put("XDG_RUNTIME_DIR", rt);
    try env.put("XDG_STATE_HOME", try Io.Dir.path.join(arena, &.{ root, "state" }));
    try env.put("XDG_CONFIG_HOME", try Io.Dir.path.join(arena, &.{ root, "config" }));

    var core_proc = try std.process.spawn(io, .{
        .argv = &.{ exe, "serve", "--stdio", "--no-init", "--model", "fake" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer core_proc.kill(io);

    const runtime_parent = try runtime.runtimeParent(arena, io, &env);
    var live_id: ?[]const u8 = null;
    const wait_deadline = Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (Io.Clock.awake.now(io).toMilliseconds() < wait_deadline) {
        const live = runtime.liveCores(arena, io, runtime_parent) catch &.{};
        if (live.len > 0 and Cores.socketAccepts(io, live[0].socket)) {
            live_id = live[0].id;
            break;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch break;
    }
    const sid = live_id orelse return error.CoreSocketTimedOut;

    var web_proc = try std.process.spawn(io, .{
        .argv = &.{ exe, "web", "--attach", sid, "--port", "0" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer web_proc.kill(io);

    const web_out = web_proc.stdout.?;
    var buf: [512]u8 = undefined;
    var r = web_out.readerStreaming(io, &buf);
    var line: Io.Writer.Allocating = .init(arena);
    _ = try r.interface.streamDelimiterLimit(&line.writer, '\n', .limited(512));

    const url = std.mem.trim(u8, line.written(), "\r\n");
    const prefix = "http://127.0.0.1:";
    try testing.expectStringStartsWith(url, prefix);
    const after = url[prefix.len..];
    const slash = std.mem.findScalar(u8, after, '/').?;
    const port = try std.fmt.parseInt(u16, after[0..slash], 10);
    const token = after[slash + "/?token=".len ..];
    const host = try arena.print("127.0.0.1:{d}", .{port});

    const open_res = try rawHttp(arena, io, port, "POST", try arena.print("/open?token={s}", .{token}), host, "{}");
    try testing.expectEqual(@as(u16, 200), open_res.status);
    try testing.expect(std.mem.find(u8, open_res.body, sid) != null);

    core_proc.kill(io);
    const term = try web_proc.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
}

test "web: serveDiskAsset serves any file in the directory and rejects path traversal" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const ui = try Io.Dir.path.join(arena, &.{ tmp.path(), "ui" });
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(arena, &.{ ui, "assets" }));
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ ui, "index.html" }),
        .data = "<html>ok</html>",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ ui, "assets", "app.css" }),
        .data = "body {}",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "secret.js" }),
        .data = "secret",
    });

    const index = serveDiskAsset(arena, io, ui, "/").?;
    try testing.expectEqualStrings("<html>ok</html>", index.content);
    try testing.expectEqualStrings("text/html; charset=utf-8", index.content_type);
    const css = serveDiskAsset(arena, io, ui, "/assets/app.css").?;
    try testing.expectEqualStrings("body {}", css.content);
    try testing.expectEqualStrings("text/css; charset=utf-8", css.content_type);
    try testing.expect(serveDiskAsset(arena, io, ui, "/missing.js") == null);
    try testing.expect(serveDiskAsset(arena, io, ui, "/../secret.js") == null);
    try testing.expect(serveDiskAsset(arena, io, ui, "/%2e%2e/secret.js") == null);
}

test "web: contentType maps file extensions to media types" {
    try testing.expectEqualStrings("text/html; charset=utf-8", contentType("index.html"));
    try testing.expectEqualStrings("text/javascript; charset=utf-8", contentType("assets/app.mjs"));
    try testing.expectEqualStrings("image/svg+xml", contentType("icon.SVG"));
    try testing.expectEqualStrings("application/manifest+json", contentType("app.webmanifest"));
    try testing.expectEqualStrings("application/octet-stream", contentType("LICENSE"));
}

fn stopFakeCore(
    io: Io,
    stopping: *std.atomic.Value(bool),
    addr: *const Io.net.UnixAddress,
    task: *Io.Future(void),
) void {
    stopping.store(true, .release);
    if (addr.connect(io)) |conn| conn.close(io) else |_| {}
    task.cancel(io);
}

/// Echoes each line of each connection until `stop` holds.
fn echoCore(io: Io, server: *Io.net.Server, stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.acquire)) {
        const conn = server.accept(io) catch return;
        defer conn.close(io);
        if (stop.load(.acquire)) return;
        var read_buf: [1024]u8 = undefined;
        var write_buf: [1024]u8 = undefined;
        var reader = conn.reader(io, &read_buf);
        var writer = conn.writer(io, &write_buf);
        while (reader.interface.takeDelimiterInclusive('\n') catch null) |line| {
            writer.interface.writeAll(line) catch break;
            writer.interface.flush() catch break;
        }
    }
}

/// Returns the next message that is not a status.
fn nextPageMessage(arena: Allocator, conn: *ws.Conn) !ws.Message {
    while (true) {
        var message = try conn.readMessage();
        if (message == .text and std.mem.startsWith(u8, message.text, "{\"event\":\"status\"")) {
            message.deinit(arena);
            continue;
        }
        return message;
    }
}

test "web: a WebSocket carries a page's requests in order, the core's messages, and the server's events" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    const unix_addr = try runtime.unixAddress(sock_path);
    var unix_server = try unix_addr.listen(io, .{});
    defer unix_server.deinit(io);
    var stopping: std.atomic.Value(bool) = .init(false);
    var core_task = try io.concurrent(echoCore, .{ io, &unix_server, &stopping });
    defer stopFakeCore(io, &stopping, &unix_addr, &core_task);

    const addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);
    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.cores.setFirst(.{ .live = sock_path });
    app.bridge.disconnect_grace_ms = 0;
    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    var stopped = false;
    defer if (!stopped) {
        app.requestStop();
        _ = run_task.await(io);
    };

    var http_client: net_http.Client = .{ .allocator = testing.allocator, .io = io };
    defer http_client.deinit();
    const base = try arena.print("ws://127.0.0.1:{d}/connect", .{port});

    try testing.expectError(error.HandshakeRejected, ws.Conn.connect(arena, &http_client, try .parse(base), .{}, null));
    const plain = try rawHttp(
        arena,
        io,
        port,
        "GET",
        "/connect?token=tok123",
        try arena.print("127.0.0.1:{d}", .{port}),
        "",
    );
    try testing.expectEqual(400, plain.status);

    const missing = try ws.Conn.connect(
        arena,
        &http_client,
        try .parse(try arena.print("{s}?token=tok123&session=missing", .{base})),
        .{},
        null,
    );
    defer missing.deinit();
    const refused = try missing.readMessage();
    try testing.expectEqual(4404, refused.close.code);

    const page = try ws.Conn.connect(
        arena,
        &http_client,
        try .parse(try arena.print("{s}?token=tok123", .{base})),
        .{},
        null,
    );
    defer page.deinit();
    try page.writeText("{\"id\":1,\n\"method\":\"status\"}");
    for (2..20) |id| try page.writeText(try arena.print("{{\"id\":{d},\"method\":\"status\"}}", .{id}));
    try testing.expectEqualStrings("{\"id\":1, \"method\":\"status\"}", (try nextPageMessage(arena, page)).text);
    for (2..20) |id| {
        const expected = try arena.print("{{\"id\":{d},\"method\":\"status\"}}", .{id});
        try testing.expectEqualStrings(expected, (try nextPageMessage(arena, page)).text);
    }

    app.requestReload();
    try testing.expectEqualStrings("{\"event\":\"reload\"}", (try nextPageMessage(arena, page)).text);
    const closed = try nextPageMessage(arena, page);
    try testing.expectEqual(1001, closed.close.code);
    try testing.expectEqual(RunOutcome.reload, run_task.await(io));
    stopped = true;
}

test "web: in-process App serves HTTP, SSE, RPC, and reload cleanly under TSan" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    const unix_addr = try runtime.unixAddress(sock_path);
    var unix_server = try unix_addr.listen(io, .{});
    defer unix_server.deinit(io);

    // Minimal echo core over Unix socket (loop to ignore liveness probes).
    var stopping: std.atomic.Value(bool) = .init(false);
    var core_task = try io.concurrent(struct {
        fn run(srv: *Io.net.Server, stop: *std.atomic.Value(bool), task_io: Io) void {
            while (!stop.load(.acquire)) {
                const conn = srv.accept(task_io) catch return;
                defer conn.close(task_io);
                if (stop.load(.acquire)) return;
                var rbuf: [1024]u8 = undefined;
                var wbuf: [1024]u8 = undefined;
                var r = conn.reader(task_io, &rbuf);
                var w = conn.writer(task_io, &wbuf);
                var line_buf: [1024]u8 = undefined;
                var aw: Io.Writer = .fixed(&line_buf);
                _ = r.interface.streamDelimiterLimit(&aw, '\n', .limited(line_buf.len)) catch continue;
                w.interface.writeAll(aw.buffered()) catch continue;
                w.interface.writeByte('\n') catch continue;
                w.interface.flush() catch continue;
                _ = r.interface.takeByte() catch continue;
                _ = r.interface.takeByte() catch continue;
            }
        }
    }.run, .{ &unix_server, &stopping, io });
    defer stopFakeCore(io, &stopping, &unix_addr, &core_task);

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.cores.setFirst(.{ .live = sock_path });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const sse_addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const sse_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_stream.close(io);
    var sse_wbuf: [512]u8 = undefined;
    var sse_w = sse_stream.writer(io, &sse_wbuf);
    try sse_w.interface.print("GET /events?token=tok123 HTTP/1.1\r\nHost: {s}\r\n\r\n", .{host});
    try sse_w.interface.flush();

    var sse_rbuf: [4096]u8 = undefined;
    var sse_r = sse_stream.reader(io, &sse_rbuf);
    const hello = try readSseEventData(arena, &sse_r.interface, "hello");
    const parsed_hello = try std.json.parseFromSlice(std.json.Value, arena, hello, .{});
    const cid = parsed_hello.value.object.get("client").?.string;

    const rpc_res = try rawHttp(
        arena,
        io,
        port,
        "POST",
        try arena.print("/rpc?token=tok123&client={s}", .{cid}),
        host,
        "{\"id\":9,\"method\":\"status\"}",
    );
    try testing.expectEqual(@as(u16, 204), rpc_res.status);
    const echoed = try readSseEventData(arena, &sse_r.interface, "message");
    try testing.expectEqualStrings("{\"id\":9,\"method\":\"status\"}", echoed);

    const live_dir = try Io.Dir.path.join(arena, &.{ tmp.path(), "s1" });
    try Io.Dir.cwd().createDirPath(io, live_dir);
    const live_addr = try runtime.unixAddress(try Io.Dir.path.join(arena, &.{ live_dir, "sock" }));
    var live_server = try live_addr.listen(io, .{});
    defer live_server.deinit(io);
    var live_core = try io.concurrent(serveStatus, .{ io, &live_server });
    defer live_core.cancel(io);
    var status = try readSseEventData(arena, &sse_r.interface, "status");
    if (std.mem.eql(u8, status, "{}")) status = try readSseEventData(arena, &sse_r.interface, "status");
    try testing.expectEqualStrings("{\"s1\":{\"state\":\"working\",\"activity\":\"Testing\",\"jobs\":2}}", status);

    const rel = try rawHttp(arena, io, port, "POST", "/reload?token=tok123", host, "");
    try testing.expectEqual(@as(u16, 204), rel.status);
    _ = try readSseEventData(arena, &sse_r.interface, "reload");

    const outcome = run_task.await(io);
    try testing.expectEqual(RunOutcome.reload, outcome);
}

test "web: a server keeps running when the file that would replace it cannot run" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .own_exe = try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" }),
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;
    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    var stopped = false;
    defer if (!stopped) {
        app.requestStop();
        _ = run_task.await(io);
    };

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const missing = try rawHttp(arena, io, port, "POST", "/reload?token=tok123", host, "");
    try testing.expectEqual(503, missing.status);
    try testing.expect(std.mem.find(u8, missing.body, "cannot restart") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "jig", .data = "" });
    const plain = try rawHttp(arena, io, port, "POST", "/reload?token=tok123", host, "");
    try testing.expectEqual(503, plain.status);

    sig_reload.store(true, .release);
    const deadline = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }).toDeadline(io);
    while (sig_reload.load(.acquire)) {
        if (deadline.toDurationFromNow(io).?.raw.nanoseconds <= 0) {
            sig_reload.store(false, .release);
            return error.TestTimedOut;
        }
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    const status = try rawHttp(arena, io, port, "GET", "/status?token=tok123", host, "");
    try testing.expectEqual(200, status.status);

    try tmp.dir.setFilePermissions(io, "jig", .executable_file, .{});
    const ready = try rawHttp(arena, io, port, "POST", "/reload?token=tok123", host, "");
    try testing.expectEqual(204, ready.status);
    stopped = true;
    try testing.expectEqual(RunOutcome.reload, run_task.await(io));
}

test "web: only the page itself can call the API from a browser" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });

    var run_task = try io.concurrent(App.run, .{&app});
    defer {
        app.stop_requested.store(true, .release);
        app.cores.changed.set(io);
        _ = run_task.await(io);
        _ = app.close();
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const cases = [_]struct { []const u8, u16 }{
        .{ "", 200 },
        .{ "Sec-Fetch-Site: same-origin\r\n", 200 },
        .{ "Sec-Fetch-Site: none\r\n", 200 },
        .{ "Sec-Fetch-Site: same-site\r\n", 403 },
        .{ "Sec-Fetch-Site: cross-site\r\n", 403 },
    };
    for (cases) |case| {
        const headers, const expected = case;
        const res = try rawHttpWithHeaders(arena, io, port, "GET", "/status?token=tok123", host, headers, "");
        try testing.expectEqual(expected, res.status);
    }
    const link = try rawHttpWithHeaders(arena, io, port, "GET", "/sw.js", host, "Sec-Fetch-Site: cross-site\r\n", "");
    try testing.expect(link.status != 403);
}

test "web: static embedded assets send ETag, Cache-Control, and 304 on If-None-Match" {
    if (web_ui.files.len == 0) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });

    var run_task = try io.concurrent(App.run, .{&app});
    defer {
        app.stop_requested.store(true, .release);
        app.cores.changed.set(io);
        _ = run_task.await(io);
        _ = app.close();
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const app_js = try rawHttpWithHeaders(arena, io, port, "GET", "/app.js", host, "", "");
    try testing.expectEqual(@as(u16, 200), app_js.status);
    const app_etag = findHeader(app_js.headers, "etag") orelse return error.MissingEtag;
    try testing.expectEqualStrings("private, no-cache", findHeader(app_js.headers, "cache-control") orelse "");

    const not_mod = try rawHttpWithHeaders(
        arena,
        io,
        port,
        "GET",
        "/app.js",
        host,
        try arena.print("If-None-Match: {s}\r\n", .{app_etag}),
        "",
    );
    try testing.expectEqual(@as(u16, 304), not_mod.status);
    try testing.expectEqual(@as(usize, 0), not_mod.body.len);

    const vendor = try rawHttpWithHeaders(arena, io, port, "GET", "/vendor/zig.min.js", host, "", "");
    try testing.expectEqual(@as(u16, 200), vendor.status);
    try testing.expect(findHeader(vendor.headers, "etag") != null);
    try testing.expectEqualStrings("private, no-cache", findHeader(vendor.headers, "cache-control") orelse "");
    const vendor_type = findHeader(vendor.headers, "content-type") orelse "";
    try testing.expectEqualStrings("text/javascript; charset=utf-8", vendor_type);

    const index = try rawHttpWithHeaders(arena, io, port, "GET", "/", host, "", "");
    try testing.expectEqual(@as(u16, 200), index.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", findHeader(index.headers, "content-type") orelse "");
    try testing.expect(std.mem.find(u8, index.body, "<script") != null);

    const gz = try rawHttpWithHeaders(
        arena,
        io,
        port,
        "GET",
        "/app.js",
        host,
        "Accept-Encoding: gzip\r\n",
        "",
    );
    try testing.expectEqual(@as(u16, 200), gz.status);
    try testing.expectEqualStrings("gzip", findHeader(gz.headers, "content-encoding") orelse "");
    try testing.expectEqualStrings("Accept-Encoding", findHeader(gz.headers, "vary") orelse "");
    const gz_etag = findHeader(gz.headers, "etag") orelse return error.MissingEtag;
    try testing.expect(!std.mem.eql(u8, app_etag, gz_etag));
    try testing.expect(findHeader(app_js.headers, "content-encoding") == null);
    try testing.expect(gz.body.len < app_js.body.len / 2);
    try testing.expectEqualStrings(app_js.body, try gunzip(arena, gz.body));

    const gz_not_mod = try rawHttpWithHeaders(
        arena,
        io,
        port,
        "GET",
        "/app.js",
        host,
        try arena.print("Accept-Encoding: gzip\r\nIf-None-Match: {s}\r\n", .{gz_etag}),
        "",
    );
    try testing.expectEqual(@as(u16, 304), gz_not_mod.status);
    try testing.expectEqual(@as(usize, 0), gz_not_mod.body.len);
}

test "web: SSE streams gzip with sync-flush when Accept-Encoding includes gzip" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "sock" });
    const unix_addr = try runtime.unixAddress(sock_path);
    var unix_server = try unix_addr.listen(io, .{});
    defer unix_server.deinit(io);

    var stopping: std.atomic.Value(bool) = .init(false);
    var core_task = try io.concurrent(struct {
        fn run(srv: *Io.net.Server, stop: *std.atomic.Value(bool), task_io: Io) void {
            while (!stop.load(.acquire)) {
                const conn = srv.accept(task_io) catch return;
                defer conn.close(task_io);
                if (stop.load(.acquire)) return;
                var rbuf: [1024]u8 = undefined;
                var wbuf: [1024]u8 = undefined;
                var r = conn.reader(task_io, &rbuf);
                var w = conn.writer(task_io, &wbuf);
                var line_buf: [1024]u8 = undefined;
                var aw: Io.Writer = .fixed(&line_buf);
                _ = r.interface.streamDelimiterLimit(&aw, '\n', .limited(line_buf.len)) catch continue;
                w.interface.writeAll(aw.buffered()) catch continue;
                w.interface.writeByte('\n') catch continue;
                w.interface.writeAll("{\"n\":2}\n{\"n\":3}\n") catch continue;
                w.interface.flush() catch continue;
                _ = r.interface.takeByte() catch continue;
                _ = r.interface.takeByte() catch continue;
            }
        }
    }.run, .{ &unix_server, &stopping, io });
    defer stopFakeCore(io, &stopping, &unix_addr, &core_task);

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.cores.setFirst(.{ .live = sock_path });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer {
        app.stop_requested.store(true, .release);
        app.cores.changed.set(io);
        _ = run_task.await(io);
        _ = app.close();
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const sse_addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const sse_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_stream.close(io);
    var sse_wbuf: [512]u8 = undefined;
    var sse_w = sse_stream.writer(io, &sse_wbuf);
    try sse_w.interface.print(
        "GET /events?token=tok123 HTTP/1.1\r\nHost: {s}\r\nAccept-Encoding: br, gzip, deflate\r\n\r\n",
        .{host},
    );
    try sse_w.interface.flush();

    var sse_rbuf: [4096]u8 = undefined;
    var sse_r = sse_stream.reader(io, &sse_rbuf);
    var hdr_buf: Io.Writer.Allocating = .init(arena);
    while (true) {
        var line: Io.Writer.Allocating = .init(arena);
        _ = try sse_r.interface.streamDelimiterLimit(&line.writer, '\n', .limited(4096));
        _ = try sse_r.interface.takeByte();
        const trimmed = std.mem.trimEnd(u8, line.written(), "\r");
        if (trimmed.len == 0) break;
        try hdr_buf.writer.writeAll(trimmed);
        try hdr_buf.writer.writeAll("\r\n");
    }
    try testing.expectEqualStrings("gzip", findHeader(hdr_buf.written(), "content-encoding") orelse "");

    var compressed: Io.Writer.Allocating = .init(arena);

    const cid = blk: {
        while (true) {
            if (sse_r.interface.bufferedLen() == 0) try sse_r.interface.fillMore();
            const avail = sse_r.interface.buffered();
            try compressed.writer.writeAll(avail);
            sse_r.interface.tossBuffered();
            const partial = decompressPrefix(arena, compressed.written());
            var partial_r: Io.Reader = .fixed(partial);
            if (readSseEventData(arena, &partial_r, "hello") catch null) |hello_json| {
                const parsed_hello = try std.json.parseFromSlice(std.json.Value, arena, hello_json, .{});
                break :blk parsed_hello.value.object.get("client").?.string;
            }
        }
    };

    const rpc_res = try rawHttp(
        arena,
        io,
        port,
        "POST",
        try arena.print("/rpc?token=tok123&client={s}", .{cid}),
        host,
        "{\"id\":1,\"method\":\"status\"}",
    );
    try testing.expectEqual(@as(u16, 204), rpc_res.status);

    while (true) {
        if (sse_r.interface.bufferedLen() == 0) try sse_r.interface.fillMore();
        const avail = sse_r.interface.buffered();
        try compressed.writer.writeAll(avail);
        sse_r.interface.tossBuffered();
        const partial = decompressPrefix(arena, compressed.written());
        if (std.mem.find(u8, partial, "data: {\"n\":3}\n\n") != null) break;
    }

    const rel = try rawHttp(arena, io, port, "POST", "/reload?token=tok123", host, "");
    try testing.expectEqual(@as(u16, 204), rel.status);
    while (true) {
        if (sse_r.interface.bufferedLen() == 0) {
            sse_r.interface.fillMore() catch break;
        }
        const avail = sse_r.interface.buffered();
        if (avail.len == 0) break;
        try compressed.writer.writeAll(avail);
        sse_r.interface.tossBuffered();
    }

    var full_in: Io.Reader = .fixed(compressed.written());
    const dec_buf = try arena.alloc(u8, std.compress.flate.max_window_len);
    var dec: std.compress.flate.Decompress = .init(&full_in, .gzip, dec_buf);
    var plain: Io.Writer.Allocating = .init(arena);
    _ = try dec.reader.streamRemaining(&plain.writer);
    try testing.expect(std.mem.find(u8, plain.written(), "data: {\"id\":1,\"method\":\"status\"}\n\n") != null);
    try testing.expect(std.mem.find(u8, plain.written(), "data: {\"n\":2}\n\n") != null);
    try testing.expect(std.mem.find(u8, plain.written(), "data: {\"n\":3}\n\n") != null);
    try testing.expect(std.mem.find(u8, plain.written(), "event: reload\ndata: {}\n\n") != null);
}

test "web: /events with attach pipelines the client's attach, subscribe, and replay over local socket" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sid = "20260101T000000-abcdef01";
    const sess_dir = try Io.Dir.path.join(arena, &.{ tmp.path(), sid });
    try Io.Dir.cwd().createDirPath(io, sess_dir);
    const sock_path = try Io.Dir.path.join(arena, &.{ sess_dir, "sock" });
    const unix_addr = try runtime.unixAddress(sock_path);
    var unix_server = try unix_addr.listen(io, .{});
    defer unix_server.deinit(io);

    var stopping: std.atomic.Value(bool) = .init(false);
    var core_task = try io.concurrent(struct {
        fn run(srv: *Io.net.Server, stop: *std.atomic.Value(bool), task_io: Io) void {
            while (!stop.load(.acquire)) {
                const conn = srv.accept(task_io) catch return;
                defer conn.close(task_io);
                if (stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var r = conn.reader(task_io, &rbuf);
                var w = conn.writer(task_io, &wbuf);
                var n: usize = 0;
                var ok = true;
                while (n < 3) : (n += 1) {
                    var line_buf: [4096]u8 = undefined;
                    var aw: Io.Writer = .fixed(&line_buf);
                    _ = r.interface.streamDelimiterLimit(&aw, '\n', .limited(line_buf.len)) catch {
                        ok = false;
                        break;
                    };
                    _ = r.interface.takeByte() catch {
                        ok = false;
                        break;
                    };
                    w.interface.writeAll(aw.buffered()) catch {
                        ok = false;
                        break;
                    };
                    w.interface.writeByte('\n') catch {
                        ok = false;
                        break;
                    };
                    w.interface.flush() catch {
                        ok = false;
                        break;
                    };
                }
                if (!ok) continue;
                _ = r.interface.takeByte() catch continue;
            }
        }
    }.run, .{ &unix_server, &stopping, io });
    defer stopFakeCore(io, &stopping, &unix_addr, &core_task);

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer {
        app.stop_requested.store(true, .release);
        app.cores.changed.set(io);
        _ = run_task.await(io);
        _ = app.close();
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const sse_addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const sse_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_stream.close(io);
    var sse_wbuf: [512]u8 = undefined;
    var sse_w = sse_stream.writer(io, &sse_wbuf);
    try sse_w.interface.print(
        "GET /events?token=tok123&session={s}&attach=%7B%22name%22%3A%22custom%22%7D&limit=120 HTTP/1.1\r\n" ++
            "Host: {s}\r\n\r\n",
        .{ sid, host },
    );
    try sse_w.interface.flush();

    var sse_rbuf: [4096]u8 = undefined;
    var sse_r = sse_stream.reader(io, &sse_rbuf);
    _ = try readSseEventData(arena, &sse_r.interface, "hello");
    const m1 = try readSseEventData(arena, &sse_r.interface, "message");
    const m2 = try readSseEventData(arena, &sse_r.interface, "message");
    const m3 = try readSseEventData(arena, &sse_r.interface, "message");
    try testing.expectEqualStrings("{\"id\":1,\"method\":\"attach\",\"params\":{\"name\":\"custom\"}}", m1);
    try testing.expect(std.mem.find(u8, m2, "\"method\":\"subscribe\"") != null);
    try testing.expect(std.mem.find(u8, m3, "\"method\":\"replay\"") != null);
    try testing.expect(std.mem.find(u8, m3, "\"limit\":120") != null);
}

/// Answers each status request as a session that runs.
fn serveStatus(io: Io, server: *Io.net.Server) void {
    while (true) {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var in: [512]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        _ = reader.interface.takeDelimiterInclusive('\n') catch continue;
        writer.interface.writeAll(
            "{\"id\":0,\"result\":{\"session\":{\"id\":\"s1\",\"state\":\"running\"," ++
                "\"activity\":\"Testing\",\"jobs\":2}}}\n",
        ) catch continue;
        writer.interface.flush() catch continue;
    }
}

fn decompressPrefix(arena: Allocator, raw: []const u8) []const u8 {
    var in: Io.Reader = .fixed(raw);
    const dec_buf = arena.alloc(u8, std.compress.flate.max_window_len) catch return "";
    var dec: std.compress.flate.Decompress = .init(&in, .gzip, dec_buf);
    var out: Io.Writer.Allocating = .init(arena);
    _ = dec.reader.streamRemaining(&out.writer) catch {}; // ziglint-ignore: Z026
    if (dec.reader.bufferedLen() > 0) {
        out.writer.writeAll(dec.reader.buffered()) catch {}; // ziglint-ignore: Z026
    }
    return out.written();
}

test "web: acceptsGzipHeader and etagHeaderMatches handle edge cases" {
    try testing.expect(acceptsGzipHeader("gzip, deflate, br"));
    try testing.expect(acceptsGzipHeader("GZIP; q=0.5"));
    try testing.expect(acceptsGzipHeader("gzip; quality=0"));
    try testing.expect(!acceptsGzipHeader("gzip;q=0"));
    try testing.expect(!acceptsGzipHeader("gzip;q=nan"));
    try testing.expect(!acceptsGzipHeader("gzip;q=abc"));
    try testing.expect(!acceptsGzipHeader("deflate, br"));

    try testing.expect(etagHeaderMatches("\"abc\"", "\"abc\""));
    try testing.expect(etagHeaderMatches("W/\"abc\"", "\"abc\""));
    try testing.expect(etagHeaderMatches("\"x\", \"abc\"", "\"abc\""));
    try testing.expect(etagHeaderMatches("*", "\"abc\""));
    try testing.expect(!etagHeaderMatches("\"def\"", "\"abc\""));
}

test "web: /dirs lists matching subdirectories and /open validates cwd" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "beta");
    try tmp.dir.createDirPath(io, "Alpha");
    try tmp.dir.createDirPath(io, "alpine");
    try tmp.dir.createDirPath(io, ".hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hi" });

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    defer {
        app.requestReload();
        _ = run_task.await(io);
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});

    // /dirs requires the token.
    const no_tok = try rawHttp(arena, io, port, "GET", "/dirs?path=~", host, "");
    try testing.expectEqual(@as(u16, 403), no_tok.status);

    // Listing tmp/ returns sorted visible subdirectories (excluding note.txt and .hidden).
    const list_all = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/dirs?token=tok123&path={s}/", .{tmp.path()}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), list_all.status);
    const parsed_all = try std.json.parseFromSlice([][]const u8, arena, list_all.body, .{});
    try testing.expectEqual(@as(usize, 4), parsed_all.value.len);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "Alpha" }), parsed_all.value[0]);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "alpine" }), parsed_all.value[1]);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "beta" }), parsed_all.value[2]);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "rt" }), parsed_all.value[3]);

    // Case-insensitive prefix filter.
    const list_al = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/dirs?token=tok123&path={s}/al", .{tmp.path()}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), list_al.status);
    const parsed_al = try std.json.parseFromSlice([][]const u8, arena, list_al.body, .{});
    try testing.expectEqual(@as(usize, 2), parsed_al.value.len);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "Alpha" }), parsed_al.value[0]);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), "alpine" }), parsed_al.value[1]);

    // Explicit dot prefix includes hidden directories.
    const list_dot = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/dirs?token=tok123&path={s}/.", .{tmp.path()}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), list_dot.status);
    const parsed_dot = try std.json.parseFromSlice([][]const u8, arena, list_dot.body, .{});
    try testing.expectEqual(@as(usize, 1), parsed_dot.value.len);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ tmp.path(), ".hidden" }), parsed_dot.value[0]);

    // Tilde expands to HOME.
    const list_home = try rawHttp(arena, io, port, "GET", "/dirs?token=tok123&path=~", host, "");
    try testing.expectEqual(@as(u16, 200), list_home.status);
    try testing.expectEqualStrings(list_all.body, list_home.body);

    // Missing directory returns empty array.
    const list_missing = try rawHttp(
        arena,
        io,
        port,
        "GET",
        try arena.print("/dirs?token=tok123&path={s}/missing/", .{tmp.path()}),
        host,
        "",
    );
    try testing.expectEqual(@as(u16, 200), list_missing.status);
    try testing.expectEqualStrings("[]", list_missing.body);

    // /open rejects missing cwd and non-directory cwd with 400.
    const open_missing = try rawHttp(
        arena,
        io,
        port,
        "POST",
        "/open?token=tok123",
        host,
        try arena.print("{{\"session\":\"new\",\"cwd\":\"{s}/missing\"}}", .{tmp.path()}),
    );
    try testing.expectEqual(@as(u16, 400), open_missing.status);

    const open_file = try rawHttp(
        arena,
        io,
        port,
        "POST",
        "/open?token=tok123",
        host,
        try arena.print("{{\"session\":\"new\",\"cwd\":\"{s}/note.txt\"}}", .{tmp.path()}),
    );
    try testing.expectEqual(@as(u16, 400), open_file.status);
}

test "web: DELETE /sessions removes unlocked sessions and rejects locked, missing, or unauthenticated requests" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sessions_root = try Io.Dir.path.join(arena, &.{ tmp.path(), "sessions" });
    const proj = try Io.Dir.path.join(arena, &.{ tmp.path(), "proj" });
    try Io.Dir.cwd().createDirPath(io, proj);

    const sdir = try session_dirs.openDir(io, sessions_root, proj);
    defer sdir.close(io);

    const sid = "20260102T060000-abcdef03";
    const held = try writeSession(arena, io, sdir, sid, proj, "hello");

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = sessions_root,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    defer {
        app.requestReload();
        _ = run_task.await(io);
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});

    const del_url = try arena.print("/sessions?token=tok123&session={s}", .{sid});

    const no_tok = try rawHttp(arena, io, port, "DELETE", try arena.print("/sessions?session={s}", .{sid}), host, "");
    try testing.expectEqual(@as(u16, 403), no_tok.status);

    const no_sid = try rawHttp(arena, io, port, "DELETE", "/sessions?token=tok123", host, "");
    try testing.expectEqual(@as(u16, 400), no_sid.status);

    const locked = try rawHttp(arena, io, port, "DELETE", del_url, host, "");
    try testing.expectEqual(@as(u16, 409), locked.status);

    held.close(io);

    const deleted = try rawHttp(arena, io, port, "DELETE", del_url, host, "");
    try testing.expectEqual(@as(u16, 204), deleted.status);

    const gone = try rawHttp(arena, io, port, "DELETE", del_url, host, "");
    try testing.expectEqual(@as(u16, 404), gone.status);
}

test "web: every endpoint refuses a request without the token" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sessions_root = try Io.Dir.path.join(arena, &.{ tmp.path(), "sessions" });

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = sessions_root,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    defer {
        app.requestReload();
        _ = run_task.await(io);
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});

    for (routes) |route| {
        const method = @tagName(route.method);
        const missing = try rawHttp(arena, io, port, method, route.path, host, "{}");
        try testing.expectEqual(403, missing.status);
        const wrong = try rawHttp(arena, io, port, method, try arena.print("{s}?token=no", .{route.path}), host, "{}");
        try testing.expectEqual(403, wrong.status);
    }
    try testing.expect(!app.stop_requested.load(.acquire));
}

test "web: GET /search requires token and returns matching session snippets" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sessions_root = try Io.Dir.path.join(arena, &.{ tmp.path(), "sessions" });
    const proj = try Io.Dir.path.join(arena, &.{ tmp.path(), "proj" });
    try Io.Dir.cwd().createDirPath(io, proj);

    const sdir = try session_dirs.openDir(io, sessions_root, proj);
    defer sdir.close(io);

    const sid = "20260102T090000-abcdef44";
    (try writeSession(arena, io, sdir, sid, proj, "debug zebra socket timeout")).close(io);

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = sessions_root,
        .assets_dir = null,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    defer {
        app.requestReload();
        _ = run_task.await(io);
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});

    const no_tok = try rawHttp(arena, io, port, "GET", "/search?q=zebra", host, "");
    try testing.expectEqual(@as(u16, 403), no_tok.status);

    const hit = try rawHttp(arena, io, port, "GET", "/search?token=tok123&q=zebra+timeout", host, "");
    try testing.expectEqual(@as(u16, 200), hit.status);
    const matches = try std.json.parseFromSlice([]session_dirs.SearchMatch, arena, hit.body, .{});
    try testing.expectEqual(@as(usize, 1), matches.value.len);
    try testing.expectEqualStrings(sid, matches.value[0].id);
    try testing.expect(session_dirs.findIgnoreCase(matches.value[0].snippet, "zebra") != null);
}

test "web: GET /doc serves the installed docs without a token and nothing outside them" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const docs = try Io.Dir.path.join(arena, &.{ tmp.path(), "doc" });
    try Io.Dir.cwd().createDirPath(io, try Io.Dir.path.join(arena, &.{ docs, "examples" }));
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ docs, "index.md" }),
        .data = "# Docs\n",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ docs, "examples", "a.lua" }),
        .data = "return 1\n",
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "secret" }),
        .data = "x",
    });

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env = try tmp.env(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
        .docs_dir = docs,
    });
    app.bridge.disconnect_grace_ms = 0;

    var run_task = try io.concurrent(App.run, .{&app});
    defer _ = app.close();
    defer {
        app.requestReload();
        _ = run_task.await(io);
    }

    const host = try arena.print("127.0.0.1:{d}", .{port});
    const index = try rawHttp(arena, io, port, "GET", "/doc/index.md", host, "");
    try testing.expectEqual(@as(u16, 200), index.status);
    try testing.expectEqualStrings("# Docs\n", index.body);
    const example = try rawHttp(arena, io, port, "GET", "/doc/examples/a.lua", host, "");
    try testing.expectEqualStrings("return 1\n", example.body);
    const outside = try rawHttp(arena, io, port, "GET", "/doc/../secret", host, "");
    try testing.expectEqual(@as(u16, 404), outside.status);
    const encoded = try rawHttp(arena, io, port, "GET", "/doc/%2e%2e/secret", host, "");
    try testing.expectEqual(@as(u16, 404), encoded.status);
    const bad_host = try rawHttp(arena, io, port, "GET", "/doc/index.md", "attacker.example", "");
    try testing.expectEqual(@as(u16, 403), bad_host.status);
}

test "web: connectEventsClient returns Unavailable while stopping without opening a session" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const sid = "20261204T000000-00000001";
    try tmp.dir.createDirPath(io, sid);
    const sock_path = try Io.Dir.path.join(arena, &.{ tmp.path(), sid, "sock" });
    const unix_addr = try runtime.unixAddress(sock_path);
    var unix_server = try unix_addr.listen(io, .{});
    defer unix_server.deinit(io);

    const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    const listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok123",
        .jig_exe = "/nonexistent",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    defer _ = app.close();
    app.bridge.closeAll();

    try testing.expectError(error.Unavailable, app.connectEventsClient(arena, sid));
}

fn findHeader(headers: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, headers, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn readSseEventData(arena: Allocator, reader: *Io.Reader, wanted_event: []const u8) ![]const u8 {
    var cur_event: []const u8 = "message";
    var cur_data: ?[]const u8 = null;
    while (true) {
        var line: Io.Writer.Allocating = .init(arena);
        _ = try reader.streamDelimiterLimit(&line.writer, '\n', .limited(64 * 1024));
        _ = try reader.takeByte();
        const text = std.mem.trimEnd(u8, line.written(), "\r");
        if (text.len == 0) {
            if (cur_data) |data| {
                if (std.mem.eql(u8, cur_event, wanted_event)) return data;
            }
            cur_event = "message";
            cur_data = null;
            continue;
        }
        if (std.mem.startsWith(u8, text, "event:")) {
            cur_event = std.mem.trim(u8, text["event:".len..], " \t");
        } else if (std.mem.startsWith(u8, text, "data:")) {
            cur_data = std.mem.trim(u8, text["data:".len..], " \t");
        }
    }
}

const RawHttpResponse = struct {
    status: u16,
    headers: []const u8 = "",
    body: []const u8,
};

fn writeSession(arena: Allocator, io: Io, dir: Io.Dir, id: []const u8, cwd: []const u8, text: []const u8) !Io.File {
    const file = try dir.createFile(io, try arena.print("{s}.jsonl", .{id}), .{
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    errdefer file.close(io);
    try file.writeStreamingAll(io, try arena.print(
        "{{\"type\":\"session\",\"version\":1,\"id\":\"{s}\",\"cwd\":{f},\"time\":0}}\n" ++
            "{{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":0,\"text\":{f}}}\n",
        .{ id, std.json.fmt(cwd, .{}), std.json.fmt(text, .{}) },
    ));
    return file;
}

fn rawHttp(
    arena: Allocator,
    io: Io,
    port: u16,
    method: []const u8,
    target: []const u8,
    host: []const u8,
    body: []const u8,
) !RawHttpResponse {
    return rawHttpWithHeaders(arena, io, port, method, target, host, "", body);
}

fn rawHttpWithHeaders(
    arena: Allocator,
    io: Io,
    port: u16,
    method: []const u8,
    target: []const u8,
    host: []const u8,
    extra_headers: []const u8,
    body: []const u8,
) !RawHttpResponse {
    const addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.print(
        "{s} {s} HTTP/1.1\r\nHost: {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ method, target, host, extra_headers, body.len },
    );
    if (body.len > 0) try writer.interface.writeAll(body);
    try writer.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var resp: Io.Writer.Allocating = .init(arena);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        try resp.writer.writeAll(chunk[0..n]);
    }
    const raw = resp.written();
    const sp1 = std.mem.findScalar(u8, raw, ' ') orelse return error.InvalidResponse;
    if (raw.len < sp1 + 4) return error.InvalidResponse;
    const status = try std.fmt.parseInt(u16, raw[sp1 + 1 .. sp1 + 4], 10);
    const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return .{ .status = status, .body = "" };
    return .{ .status = status, .headers = raw[0..sep], .body = raw[sep + 4 ..] };
}

test "web: the server pauses before it accepts again after a failure" {
    const Failing = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        var third: Io.Event = .unset;
        var waker: Io = undefined;

        fn accept(
            _: ?*anyopaque,
            _: Io.net.Socket.Handle,
            _: Io.net.Server.AcceptOptions,
        ) Io.net.Server.AcceptError!Io.net.Socket {
            if (calls.fetchAdd(1, .acq_rel) == 2) third.set(waker);
            return error.ProcessFdQuotaExceeded;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Failing.accept;
    Failing.waker = testing.io;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const bind_addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    const listener = try bind_addr.listen(io, .{ .reuse_address = true });
    var env: std.process.Environ.Map = .init(arena);
    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = listener.socket.address.getPort(),
        .token = "tok",
        .jig_exe = "/nonexistent/jig",
        .core_args = &.{},
        .runtime_parent = tmp.path(),
        .sessions_root = null,
        .assets_dir = null,
    });
    defer _ = app.close();

    const started = Io.Clock.awake.now(io);
    var accepting = try io.concurrent(App.acceptLoop, .{&app});
    defer accepting.cancel(io);
    try Failing.third.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(started.untilNow(io, .awake).nanoseconds >= 2 * runtime.accept_retry.nanoseconds);
}

test "web: App.run exits promptly when an HTTP keep-alive client stays connected" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const rt = try Io.Dir.path.join(arena, &.{ tmp.path(), "rt" });
    try Io.Dir.cwd().createDirPath(io, rt);

    const bind_addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    const listener = try bind_addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var env: std.process.Environ.Map = .init(arena);

    var app: App = undefined;
    try app.init(testing.allocator, arena, io, &env, .{
        .listener = listener,
        .port = port,
        .token = "tok",
        .jig_exe = "/nonexistent/jig",
        .core_args = &.{},
        .runtime_parent = rt,
        .sessions_root = null,
        .assets_dir = null,
    });
    defer _ = app.close();

    var stopped: Io.Event = .unset;
    const Runner = struct {
        fn go(a: *App, done: *Io.Event) void {
            _ = a.run();
            done.set(a.io);
        }
    };
    var run_task = try io.concurrent(Runner.go, .{ &app, &stopped });
    defer run_task.cancel(io);

    const addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    const keepalive = try addr.connect(io, .{ .mode = .stream });
    defer keepalive.close(io);

    var wbuf: [512]u8 = undefined;
    var writer = keepalive.writer(io, &wbuf);
    try writer.interface.print(
        "GET /status?token=tok HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: keep-alive\r\n\r\n",
        .{port},
    );
    try writer.interface.flush();

    var rbuf: [1024]u8 = undefined;
    var reader = keepalive.reader(io, &rbuf);
    const first_line = try reader.interface.takeDelimiterInclusive('\n');
    try testing.expectStringStartsWith(first_line, "HTTP/1.1 200");

    app.requestStop();
    try stopped.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    run_task.await(io);
}

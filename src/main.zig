const std = @import("std");
const vaxis = @import("vaxis");

const Core = @import("core/core.zig").Core;
const Place = @import("core/Place.zig");
const Connection = @import("core/connection.zig").Connection;
const ui_options = @import("protocol/options.zig");
const ui_status = @import("protocol/status.zig");
const Child = @import("child.zig").Child;
const noSigpipe = @import("child.zig").noSigpipe;
const Message = @import("providers/provider.zig").Message;
const helpers = @import("testing.zig");
const auth = @import("providers/auth.zig");
const compaction = @import("core/compaction.zig");
const config = @import("providers/config.zig");
const paths = @import("base/paths.zig");
const catalog = @import("providers/catalog.zig");
const extension = @import("lua/extension.zig");
const models = @import("models.zig");
const protocol = @import("protocol/protocol.zig");
const Registry = @import("tools/registry.zig").Registry;
const mcp = @import("tools/mcp.zig");
const oauth = @import("net/oauth.zig");
const http_client = @import("net/http.zig");
const builtin = @import("builtin");
const http_provider = @import("providers/http.zig");
const fake_provider = @import("providers/fake.zig");
const allow_fake = builtin.is_test or builtin.mode == .debug;
const remote = @import("remote.zig");
const Journal = @import("session/Journal.zig");
const session_dirs = @import("session/dirs.zig");
const session_list = @import("session/list.zig");
const sandbox = @import("sandbox/sandbox.zig");
const context = @import("prompt/context.zig");
const skills = @import("prompt/skills.zig");
const resources = @import("prompt/resources.zig");
const FileCache = @import("prompt/FileCache.zig");
const agents = @import("prompt/agents.zig");
const system_prompt = @import("prompt/prompt.zig");
const docs = @import("prompt/docs.zig");
const shims = @import("sandbox/shims.zig");
const runtime = @import("runtime/runtime.zig");
const Latch = @import("base/Latch.zig");
const denials = @import("sandbox/denials.zig");
const logging = @import("base/log.zig");
const trace = @import("base/trace.zig");
const tui = @import("tui/tui.zig");
const web = @import("web/web.zig");

pub const std_options: std.Options = .{
    .log_level = .debug,
    .log_scope_levels = &.{
        .{ .scope = .vaxis, .level = .err },
        .{ .scope = .vaxis_parser, .level = .err },
        .{ .scope = .vaxis_terminal, .level = .err },
    },
    .logFn = logging.write,
};

/// Restores the terminal before the default panic output when the program panics.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(message: []const u8, ret_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(message, ret_addr);
}

pub const FlagError = error{
    MissingModel,
    MissingLevel,
    UnknownLevel,
    MissingSession,
    MissingLogFile,
    UnknownArgument,
};

const StartError = error{
    UnknownModel,
    AmbiguousModel,
    ProviderUnavailable,
};

/// The model of jig's scripted provider. It is known only when a session
/// starts with it.
const fake_model: models.Entry = .{ .name = "fake", .id = "fake", .provider = config.fake_provider, .max_output = 0 };

/// `jig auth`. The key is not shown while the user types it.
fn authCommand(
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
        path,
        settings.providers,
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

fn bootstrapHost(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    config_dir: []const u8,
    exe: ?[]const u8,
    docs_dir: ?[]const u8,
    builder: *Registry.Builder,
    defaults: extension.Host.Settings,
    source: []const u8,
) !*extension.Host {
    const lua_host = try extension.Host.create(gpa, io, builder, .{});
    errdefer lua_host.destroy();
    lua_host.cwd = cwd;
    lua_host.environ = env;
    const modules_dir: ?[]const u8 = paths.modulesDir(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    try lua_host.setModuleDirs(if (modules_dir) |dir| &.{ dir, config_dir } else &.{config_dir});
    try lua_host.setPaths(.{
        .config = config_dir,
        .sessions = session_dirs.root(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        },
        .program = exe,
        .docs = docs_dir,
        .data = paths.dataDir(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        },
    });
    try lua_host.setSettings(defaults);
    try lua_host.loadSource(source, "@init.lua");
    lua_host.freezeRegistration();
    return lua_host;
}

fn loadSettings(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    problems: *std.Io.Writer,
) !extension.Host.Settings {
    const defaults: extension.Host.Settings = .{
        .providers = config.builtin_providers,
        .auth = &auth.default_sources,
    };

    const config_dir: []const u8 = paths.configDir(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => return defaults,
    };
    const source: []const u8 = source: {
        const init_path = try std.Io.Dir.path.join(arena, &.{ config_dir, "init.lua" });
        break :source std.Io.Dir.cwd().readFileAlloc(
            io,
            init_path,
            arena,
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return defaults,
        };
    };

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe: ?[]const u8 = if (std.process.executablePath(io, &exe_buffer)) |len|
        exe_buffer[0..len]
    else |_|
        null;
    const docs_dir: ?[]const u8 = if (exe) |program| try docs.dir(arena, io, program) else null;

    var builder: Registry.Builder = try .init(arena);
    const lua_host = try bootstrapHost(
        gpa,
        arena,
        io,
        env,
        cwd,
        config_dir,
        exe,
        docs_dir,
        &builder,
        defaults,
        source,
    );
    defer lua_host.destroy();

    const settings = try lua_host.readSettings(arena, defaults);
    for (lua_host.notices.items) |notice| {
        try problems.writeAll(notice.text);
        try problems.writeByte('\n');
    }
    try problems.flush();
    return settings;
}

fn docsCommand(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) !u8 {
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

    /// Disables terminal echo on stdin and saves the previous termios in
    /// `self.saved`. No-op if stdin is not a terminal.
    fn hideInput(self: *Terminal) void {
        const stdin = std.Io.File.stdin();
        if (!(stdin.isTty(self.io) catch false)) return;
        const saved = std.posix.tcgetattr(stdin.handle) catch return;
        var quiet = saved;
        quiet.lflag.ECHO = false;
        std.posix.tcsetattr(stdin.handle, .FLUSH, quiet) catch return;

        if (self.saved == null) {
            self.saved = saved;
        }
    }

    fn showInput(self: *Terminal) void {
        const saved = self.saved orelse return;
        // ziglint-ignore: Z026
        std.posix.tcsetattr(std.Io.File.stdin().handle, .FLUSH, saved) catch {};
    }
};

const Found = struct { credentials: []const config.Credential, notice: ?[]const u8 = null };

/// The credentials of the providers, from `sources` and the credential file.
fn credentialsFor(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    sources: []const auth.Source,
) !Found {
    var notice: ?[]const u8 = null;
    const store: auth.Store = store: {
        const path = auth.filePath(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => break :store .{},
        };
        break :store auth.load(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadFile => {
                notice = try arena.print("the credential file {s} is not valid; it is not used", .{path});
                break :store .{};
            },
            error.Unreadable => {
                notice = try arena.print("cannot read the credential file {s}", .{path});
                break :store .{};
            },
        };
    };
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const credentials = try auth.resolve(
        arena,
        io,
        .{ .sources = sources, .store = store, .env = env, .now_ms = now_ms, .defer_commands = true },
    );
    return .{ .credentials = credentials, .notice = notice };
}

const SessionEnv = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    limits: ?*sandbox.Sandbox,
    /// The prompt of the place where jig starts. The places that `build`
    /// makes copy it.
    prompt_source: *system_prompt.Source,
    skill_specs: []const []const u8,
    /// Where agent files are, highest priority first.
    agent_dirs: []const []const u8,
    /// The agents that `init.lua` set.
    agent_settings: []const agents.Named,
    /// The long output directory of the tree, which commands may read.
    spill: ?[]const u8 = null,
    built: std.ArrayList(*Built) = .empty,

    const Built = struct {
        place: Place,
        source: system_prompt.Source,
        kinds: tools.agent.Agents,
        limits: sandbox.Sandbox,
        arena: std.heap.ArenaAllocator,
    };

    fn deinit(self: *SessionEnv) void {
        std.debug.assert(self.built.items.len == 0);
        self.built.deinit(self.gpa);
        self.* = undefined;
    }

    fn builder(self: *SessionEnv) Place.Builder {
        return .{ .ctx = self, .build = build, .free = free };
    }

    fn dupeStrings(arena: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
        const out = try arena.alloc([]const u8, list.len);
        for (list, out) |item, *dst| dst.* = try arena.dupe(u8, item);
        return out;
    }

    /// Reads the skills and agents of `cwd`.
    fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
        const self: *SessionEnv = @ptrCast(@alignCast(ctx));
        try self.built.ensureUnusedCapacity(self.gpa, 1);
        const built = try self.gpa.create(Built);
        errdefer self.gpa.destroy(built);
        built.arena = .init(self.gpa);
        errdefer built.arena.deinit();
        const arena = built.arena.allocator();

        const owned_cwd = try arena.dupe(u8, cwd);
        var read: std.EnumSet(Core.Problem.Source) = .empty;
        var problems: std.ArrayList(Core.Problem) = .empty;
        const found = try findAgents(arena, self.io, self.environ, owned_cwd, self.agent_dirs, self.agent_settings);
        read.insert(.agents);
        for (found.notices) |text| try problems.append(arena, .{ .source = .agents, .text = text });
        const skill_dirs = try resources.expand(arena, self.environ, owned_cwd, self.skill_specs);
        const skill_found = try skills.find(arena, self.io, self.prompt_source.skill_cache, skill_dirs);
        read.insert(.skills);
        for (skill_found.notices) |text| try problems.append(arena, .{ .source = .skills, .text = text });

        built.source = self.prompt_source.*;
        built.source.cwd = owned_cwd;
        built.source.skills = skill_dirs;
        built.source.agents = try agents.section(arena, found.definitions);
        built.source.sandbox = "";
        if (try self.limitsFor(arena, owned_cwd, &problems)) |limits| {
            read.insert(.sandbox_rules);
            built.limits = limits;
            built.source.sandbox = try limits.policy.describe(arena);
        }
        built.kinds = .{ .definitions = found.definitions, .root_agent = found.root };
        built.place = .{
            .cwd = owned_cwd,
            .prompt = &built.source,
            .agents = &built.kinds,
            .read = read,
            .problems = problems.items,
            .sandbox = if (self.limits != null) &built.limits else null,
        };
        self.built.appendAssumeCapacity(built);
        return &built.place;
    }

    /// The limits of the tools in `cwd`: the rules of `init.lua` with
    /// relative patterns from `cwd`, and the fixed rules. Null when there
    /// is no sandbox.
    fn limitsFor(
        self: *SessionEnv,
        arena: std.mem.Allocator,
        cwd: []const u8,
        problems: *std.ArrayList(Core.Problem),
    ) !?sandbox.Sandbox {
        const base = self.limits orelse return null;
        const base_places = base.places orelse return null;
        var places = base_places;
        places.cwd = cwd;
        places.closed = try dupeStrings(arena, base_places.closed);
        places.sealed = try dupeStrings(arena, base_places.sealed);
        places.readable = if (self.spill) |path| try dupeStrings(arena, &.{path}) else &.{};
        var rules: std.ArrayList([]const u8) = .empty;
        var policy = try sandbox.build(arena, self.io, base.specs, places, &rules);
        for (rules.items) |text| try problems.append(arena, .{ .source = .sandbox_rules, .text = text });
        policy.shims = base.policy.shims;
        policy.blocked_exec = try dupeStrings(arena, base.policy.blocked_exec);
        policy.hidden_sockets = try dupeStrings(arena, base.policy.hidden_sockets);
        var limits = base.*;
        limits.policy = policy;
        limits.cwd = cwd;
        limits.places = places;
        limits.profile = if (base.profile.len > 0) try policy.profile(arena) else "";
        return limits;
    }

    fn free(ctx: *anyopaque, place: *Place) void {
        const self: *SessionEnv = @ptrCast(@alignCast(ctx));
        const built: *Built = @fieldParentPtr("place", place);
        const index = std.mem.findScalar(*Built, self.built.items, built).?;
        _ = self.built.swapRemove(index);
        built.arena.deinit();
        self.gpa.destroy(built);
    }
};

fn confirmFor(ctx: *anyopaque, agent: []const u8, question: []const u8, ends: []const *const Latch) bool {
    const core: *Core = @ptrCast(@alignCast(ctx));
    return core.confirm(agent, question, ends);
}

fn isFake(name: []const u8) bool {
    return allow_fake and models.indexOf((&fake_model)[0..1], name) != null;
}

/// Parsed command-line options.
pub const Flags = struct {
    /// Give the core a client on the standard streams: requests arrive on the
    /// standard input and messages leave on the standard output.
    stdio: bool = false,
    model: ?[]const u8 = null,
    level: ?models.Level = null,
    session: Session = .new,
    no_init: bool = false,
    log_file: ?[]const u8 = null,
    help: bool = false,

    pub const Session = union(enum) {
        new,
        none,
        last_used,
        id: []const u8,
    };
};

const usage =
    \\Usage:
    \\  jig [options]                  start a session in the working directory
    \\  jig serve [--stdio] [--session ID] [options]
    \\                                 run only the core
    \\  jig attach SESSION|unix://PATH|fd://N [options]
    \\                                 attach the TUI to a running or saved session
    \\  jig auth login|logout PROVIDER|mcp:SERVER
    \\                                 store or remove credentials
    \\  jig docs [TEXT...]             print or search the documentation
    \\  jig web [options]              serve the browser UI (see jig web --help)
    \\
    \\Options:
    \\  -c, --continue     resume the last session of the working directory
    \\  --no-session       keep no session file
    \\  --model NAME       start with the model NAME
    \\  --thinking LEVEL   off, low, medium, high or max
    \\  --no-init          do not run init.lua
    \\  --log-file PATH    write the standard error of the core to PATH
    \\  -h, --help         print this help
    \\
;

pub const Command = enum { ui, serve };

pub fn parseFlags(args: []const []const u8) FlagError!Flags {
    var unknown: []const u8 = undefined;
    return parseFlagsNaming(args, .ui, &unknown);
}

/// With `error.UnknownArgument`, `unknown` is the argument.
pub fn parseFlagsNaming(args: []const []const u8, command: Command, unknown: *[]const u8) FlagError!Flags {
    var flags: Flags = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const value: ?[]const u8 = if (index + 1 < args.len) args[index + 1] else null;
        if (std.mem.eql(u8, arg, "--model")) {
            flags.model = value orelse return error.MissingModel;
            index += 1;
        } else if (std.mem.eql(u8, arg, "--thinking")) {
            flags.level = std.meta.stringToEnum(
                models.Level,
                value orelse return error.MissingLevel,
            ) orelse return error.UnknownLevel;
            index += 1;
        } else if (command == .serve and std.mem.eql(u8, arg, "--session")) {
            flags.session = .{ .id = value orelse return error.MissingSession };
            index += 1;
        } else if (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c")) {
            flags.session = .last_used;
        } else if (std.mem.eql(u8, arg, "--no-session")) {
            flags.session = .none;
        } else if (command == .serve and std.mem.eql(u8, arg, "--stdio")) {
            flags.stdio = true;
        } else if (std.mem.eql(u8, arg, "--no-init")) {
            flags.no_init = true;
        } else if (std.mem.eql(u8, arg, "--log-file")) {
            flags.log_file = value orelse return error.MissingLogFile;
            index += 1;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            flags.help = true;
            return flags;
        } else {
            unknown.* = arg;
            return error.UnknownArgument;
        }
    }
    return flags;
}

/// Config models, appending the built-in `fake` model when `name` requests it
/// and no configured model uses that name.
pub fn entriesFor(arena: std.mem.Allocator, loaded: *const config.Config, name: []const u8) ![]const models.Entry {
    if (!isFake(name) or models.indexOf(loaded.models, name) != null) {
        return loaded.models;
    }
    return std.mem.concat(arena, models.Entry, &.{ loaded.models, &.{fake_model} });
}

/// The model that a core starts with, as an index in `entries`.
pub const Start = struct {
    /// Null when no model can be used.
    model: ?usize,
    /// Why `name` cannot be used.
    notice: ?[]const u8 = null,
};

/// The model `name`, or the first model that can be used when `name` is
/// empty or cannot be used.
pub fn startModel(
    arena: std.mem.Allocator,
    loaded: *const config.Config,
    entries: []const models.Entry,
    name: []const u8,
) !Start {
    if (name.len > 0) {
        if (findModel(loaded, entries, name)) |index| return .{ .model = index } else |err| {
            return .{
                .model = firstUsable(loaded, entries),
                .notice = try explainStart(arena, loaded, entries, name, err),
            };
        }
    }
    return .{ .model = firstUsable(loaded, entries) };
}

fn findModel(loaded: *const config.Config, entries: []const models.Entry, name: []const u8) StartError!usize {
    const index = models.indexOf(entries, name) orelse
        return if (models.count(entries, name) > 1) error.AmbiguousModel else error.UnknownModel;
    const provider = entries[index].provider;
    if (!std.mem.eql(u8, provider, config.fake_provider) and loaded.provider(provider) == null) {
        return error.ProviderUnavailable;
    }
    return index;
}

fn firstUsable(loaded: *const config.Config, entries: []const models.Entry) ?usize {
    for (entries, 0..) |entry, index| {
        if (!entry.pending and loaded.provider(entry.provider) != null) return index;
    }
    return null;
}

/// A model that stands for `name` until the catalog of its provider comes:
/// `provider/name` of a provider in `waiting`, or a name alone when one
/// provider waits. Null when the config has the model, or no usable
/// provider waits for it.
pub fn pendingModel(loaded: *const config.Config, waiting: []const []const u8, name: []const u8) ?models.Entry {
    if (name.len == 0 or models.indexOf(loaded.models, name) != null) return null;
    const max_output = (config.Model{ .name = "", .id = "" }).max_output;
    for (loaded.unavailable) |provider| if (prefixed(name, provider.name)) return null;
    for (loaded.providers) |provider| if (prefixed(name, provider.name)) {
        for (waiting) |candidate| if (std.mem.eql(u8, candidate, provider.name)) {
            const rest = name[provider.name.len + 1 ..];
            return .{ .name = rest, .id = rest, .provider = provider.name, .pending = true, .max_output = max_output };
        };
        return null;
    };
    var found: ?[]const u8 = null;
    for (waiting) |provider| {
        if (loaded.provider(provider) == null) continue;
        if (found != null) return null;
        found = provider;
    }
    return .{
        .name = name,
        .id = name,
        .provider = found orelse return null,
        .pending = true,
        .max_output = max_output,
    };
}

fn prefixed(name: []const u8, provider: []const u8) bool {
    return name.len > provider.len + 1 and std.mem.startsWith(u8, name, provider) and name[provider.len] == '/';
}

/// Says why the model `name` cannot start a session.
fn explainStart(
    arena: std.mem.Allocator,
    loaded: *const config.Config,
    entries: []const models.Entry,
    name: []const u8,
    err: StartError,
) ![]const u8 {
    switch (err) {
        error.UnknownModel => {
            var known: std.ArrayList(u8) = .empty;
            for (entries, 0..) |entry, index| {
                try known.print(arena, "{s}{s}/{s}", .{ if (index == 0) "" else ", ", entry.provider, entry.name });
            }
            return arena.print("unknown model {s}; known models: {s}", .{ name, known.items });
        },
        error.AmbiguousModel => {
            var known: std.ArrayList(u8) = .empty;
            for (entries) |entry| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                try known.print(
                    arena,
                    "{s}{s}/{s}",
                    .{ if (known.items.len == 0) "" else ", ", entry.provider, entry.name },
                );
            }
            return arena.print("the model {s} is in more than one provider; name one of {s}", .{ name, known.items });
        },
        error.ProviderUnavailable => {
            const provider = entries[models.indexOf(entries, name).?].provider;
            return arena.print("the model {s} cannot be used: the provider {s} is not available: {s}", .{
                name, provider, loaded.whyNot(provider) orelse "the config does not have it",
            });
        },
    }
}

fn explain(err: FlagError) []const u8 {
    return switch (err) {
        error.MissingModel => "--model needs a NAME",
        error.MissingLevel => "--thinking needs a LEVEL",
        error.UnknownLevel => "unknown thinking level; known levels: off, low, medium, high, max",
        error.MissingSession => "--session needs an ID",
        error.MissingLogFile => "--log-file needs a PATH",
        error.UnknownArgument => "unknown argument",
    };
}

/// Sends the standard error of this process, panics too, to the file at `path`.
fn logTo(io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .permissions = .fromMode(0o600) });
    defer if (file.handle != std.posix.STDERR_FILENO) file.close(io);
    // std.Io has no way to replace a standard stream; use std once it does.
    const system = std.posix.system;
    while (true) {
        switch (std.posix.errno(system.dup2(file.handle, std.posix.STDERR_FILENO))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    logging.writeFileOnly(.err, .default, format, args);
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}

/// The model and the level that a core starts with.
pub const Selected = struct { model: []const u8, level: ?models.Level };

/// The arguments of a core, from the arguments of the UI or of the core
/// before it. With an `id`, the new core goes on with that session. With
/// `selected`, it starts with that model and level, whatever the arguments
/// or the session select.
pub fn coreArgs(
    arena: std.mem.Allocator,
    exe: []const u8,
    args: []const []const u8,
    id: []const u8,
    selected: ?Selected,
) ![]const []const u8 {
    return argsOf(arena, &.{ exe, "serve", "--stdio" }, args, id, selected);
}

/// The arguments of a UI that starts again and attaches to the core at
/// `address`. The core sends the UI its session and selection, so they are
/// left out.
pub fn uiArgs(
    arena: std.mem.Allocator,
    exe: []const u8,
    address: Attach.Address,
    args: []const []const u8,
) ![]const []const u8 {
    const text = switch (address) {
        .fd => |fd| try arena.print("fd://{d}", .{fd}),
        .unix => |path| try arena.print("unix://{s}", .{path}),
        .session => |id| id,
    };
    const start = .{ exe, "attach", text };
    return (try kept(arena, &start, args, true, true)).items;
}

fn argsOf(
    arena: std.mem.Allocator,
    start: []const []const u8,
    args: []const []const u8,
    id: []const u8,
    selected: ?Selected,
) ![]const []const u8 {
    var out = try kept(arena, start, args, id.len > 0, selected != null);
    if (id.len > 0) {
        try out.appendSlice(arena, &.{ "--session", id });
    }
    if (selected) |selection| if (selection.model.len > 0) {
        try out.appendSlice(arena, &.{ "--model", selection.model });
        if (selection.level) |level| {
            try out.appendSlice(arena, &.{ "--thinking", @tagName(level) });
        }
    };
    return out.items;
}

/// Builds argv starting with `start` followed by `args` (excluding argv[0],
/// `--stdio` and dropped session/selection flags).
fn kept(
    arena: std.mem.Allocator,
    start: []const []const u8,
    args: []const []const u8,
    drop_session: bool,
    drop_selection: bool,
) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, start);
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--stdio")) {
            continue;
        }
        const selection_flag = std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "--thinking");
        const session_flag = std.mem.eql(u8, arg, "--session");
        const takes_value = selection_flag or session_flag or std.mem.eql(u8, arg, "--log-file");
        if ((drop_selection and selection_flag) or (drop_session and session_flag)) {
            index += 1;
            continue;
        }
        if (drop_session and (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c"))) {
            continue;
        }
        try out.append(arena, arg);
        if (takes_value and index + 1 < args.len) {
            index += 1;
            try out.append(arena, args[index]);
        }
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stderr_buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);

    // A shim runs outside the sandbox, so it does the least it can, before
    // jig reads anything else.
    var image_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (shims.imagePath(&image_buffer)) |image| if (shims.isShim(io, image)) {
        const shim_arena = init.arena.allocator();
        const shim_argv = try init.minimal.args.toSlice(shim_arena);
        const shim_args = try shim_arena.alloc([]const u8, shim_argv.len -| 1);
        for (shim_args, shim_argv[1..]) |*arg, given| arg.* = given;
        std.process.exit(shims.run(shim_arena, io, image, shim_args, init.environ_map, &stderr.interface));
    };

    trace.init();

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_length = try std.process.currentPath(io, &cwd_buffer);
    const cwd = cwd_buffer[0..cwd_length];

    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, argv.len);
    for (args, argv) |*arg, given| arg.* = given;
    if (args.len > 1 and std.mem.eql(u8, args[1], "auth")) {
        const settings = try loadSettings(gpa, arena, io, init.environ_map, cwd, &stderr.interface);
        std.process.exit(
            try authCommand(
                init.gpa,
                arena,
                io,
                init.environ_map,
                settings,
                args[2..],
            ),
        );
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "docs")) {
        std.process.exit(try docsCommand(arena, io, args[2..]));
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "web")) {
        logging.configureProcess(arena, io, init.environ_map, .{ .role = "web" });
        const code = try web.command(gpa, arena, io, init.environ_map, args);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (std.mem.eql(u8, std.Io.Dir.path.basename(args[0]), sandbox.launcher_name)) {
        var detail: []const u8 = "";
        const failure = sandbox.launch(arena, io, args[1..], &detail);
        switch (failure.stage) {
            .sandbox => std.debug.print(
                "jig: cannot apply the sandbox: {s}{s}{t}\n",
                .{ detail, if (detail.len == 0) "" else ": ", failure.err },
            ),
            .start => std.debug.print("jig: cannot start {s}: {t}\n", .{ args[1], failure.err }),
        }
        std.process.exit(126);
    }
    const attaches = args.len > 1 and std.mem.eql(u8, args[1], "attach");
    const attach: ?Attach = if (attaches) attachArgs(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingAddress => fail("jig attach needs a SESSION, unix://PATH, or fd://N", .{}),
        error.UnknownAddress => fail("jig attach requires a session ID, unix://PATH, or fd://N with N >= 3", .{}),
    } else null;
    const serves = args.len > 1 and std.mem.eql(u8, args[1], "serve");
    const own_args = if (serves) try std.mem.concat(arena, []const u8, &.{ args[0..1], args[2..] }) else args;
    var unknown: []const u8 = undefined;
    const flags = parseFlagsNaming(
        if (attach) |found| found.args else own_args,
        if (serves) .serve else .ui,
        &unknown,
    ) catch |err| switch (err) {
        error.UnknownArgument => fail("unknown argument: {s} (see jig --help)", .{unknown}),
        else => fail("{s}", .{explain(err)}),
    };
    if (flags.help) {
        var out = std.Io.File.stdout().writerStreaming(io, &.{});
        try out.interface.writeAll(usage);
        std.process.exit(0);
    }

    var adopted: ?Adopted = null;
    var attach_session: ?AttachSession = null;
    if (attach) |found| switch (found.address) {
        .fd, .unix => {
            adopted = .{
                .connection = found.connect(io) catch |err| switch (err) {
                    error.BadFileDescriptor => fail("jig attach: {s} is not open", .{args[2]}),
                    else => fail("jig attach: cannot connect to {s}: {t}", .{ args[2], err }),
                },
                .socket = if (found.address == .unix) found.address.unix else null,
            };
        },
        .session => |sid| {
            if (try liveCore(arena, io, init.environ_map, .{ .id = sid })) |live| {
                adopted = live;
            } else {
                const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch null;
                const found_cwd: ?[]const u8 = if (sessions_root) |root|
                    try session_dirs.findSessionCwd(arena, io, root, sid)
                else
                    null;
                const session_cwd = found_cwd orelse fail("jig attach: session {s} not found", .{sid});
                attach_session = .{ .id = sid, .cwd = session_cwd };
            }
        },
    };

    if (!serves) {
        const ended = try runUi(init, if (attach) |found| found.args else args, flags, adopted, attach_session);

        if (ended.session_id.len > 0) {
            const stdout = std.Io.File.stdout();
            var out_buffer: [256]u8 = undefined;
            var out = stdout.writerStreaming(io, &out_buffer);
            const term: std.Io.Terminal = .{
                .writer = &out.interface,
                .mode = terminalMode(io, stdout, init.environ_map),
            };
            // ziglint-ignore: Z026
            writeResumeHint(term, ended.session_id) catch {};
            // ziglint-ignore: Z026
            out.interface.flush() catch {};
        }

        if (ended.failure) |failure| {
            fail("{s}", .{failure});
        }

        return;
    }
    noSigpipe(std.posix.STDOUT_FILENO);
    if (flags.log_file) |path| logTo(io, path) catch |err| fail("cannot write to {s}: {t}", .{ path, err });
    logging.configureProcess(arena, io, init.environ_map, .{
        .role = "core",
        .explicit_log_file = flags.log_file,
    });

    const config_dir: ?[]const u8 = paths.configDir(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    const init_path: ?[]const u8 = if (config_dir != null and !flags.no_init) try std.Io.Dir.path.join(
        arena,
        &.{ config_dir.?, "init.lua" },
    ) else null;
    const init_source: ?[]const u8 = if (init_path) |path| std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(16 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => null,
        else => fail("cannot read {s}: {t}", .{ path, err }),
    } else null;

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    if (runtime.runtimeParent(arena, io, init.environ_map)) |parent| {
        runtime.removeOwned(gpa, io, parent);
    } else |_| {}

    const docs_dir = try docs.dir(arena, io, exe);
    // The settings on `jig` before `init.lua` changes them, and all there is without one.
    const defaults: extension.Host.Settings = .{
        .resources = .{
            .context = &context.default_names,
            .skills = try skills.defaults(arena, init.environ_map, config_dir),
        },
        .providers = config.builtin_providers,
        .auth = &auth.default_sources,
    };
    var settings = defaults;

    // The VM starts only for a user who has an `init.lua`.
    var builder: Registry.Builder = try .init(arena);
    var agent_kinds: tools.agent.Agents = .{};
    try builder.register(agent_kinds.tool());
    try builder.register(agent_kinds.messageTool());
    try builder.register(agent_kinds.interruptTool());
    var host: ?*extension.Host = null;
    defer if (host) |lua_host| lua_host.destroy();
    if (init_source) |source| {
        const lua_host = try bootstrapHost(
            gpa,
            arena,
            io,
            init.environ_map,
            cwd,
            config_dir.?,
            exe,
            docs_dir,
            &builder,
            defaults,
            source,
        );
        host = lua_host;
        settings = try lua_host.readSettings(arena, defaults);
    }
    var registry = builder.registry();
    if (host) |lua_host| lua_host.tool_registry = &registry;
    defer if (host) |lua_host| {
        lua_host.tool_registry = null;
    };

    const known = try credentialsFor(arena, io, init.environ_map, settings.auth);
    var problems: std.ArrayList(Core.Problem) = .empty;
    var events: std.ArrayList(protocol.Notice) = .empty;
    var catalog_notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(gpa, arena, io, init.environ_map, host, &settings, known.credentials, &catalog_notices);
    for (catalog_notices.items) |notice| {
        try problems.append(arena, .{ .source = .catalogs, .kind = notice.kind, .text = notice.text });
    }
    defer catalogs.deinit();
    var loaded = try config.build(arena, .{
        .providers = catalogs.merged,
        .credentials = known.credentials,
    }, init.environ_map);
    catalogs.loaded = &loaded;
    if (known.notice) |text| try problems.append(arena, .{ .source = .credentials, .text = text });
    if (host) |lua_host| for (lua_host.notices.items) |notice| switch (notice.level) {
        .info => try events.append(arena, .{ .kind = .info, .text = notice.text }),
        .warning => try problems.append(arena, .{ .source = .init, .kind = .warning, .text = notice.text }),
        .err => try problems.append(arena, .{ .source = .init, .text = notice.text }),
    };
    for (loaded.notices) |text| try problems.append(arena, .{ .source = .config, .text = text });

    const journal = try gpa.create(Journal);
    var earlier: ?Journal.Loaded = null;
    defer if (earlier) |loaded_session| loaded_session.deinit(gpa);
    var new_id: [Journal.id_len]u8 = undefined;
    var session_id: []const u8 = "";
    var session_dir: ?std.Io.Dir = null;
    defer if (session_dir) |dir| dir.close(io);
    const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => if (flags.session != .none) fail(
            "cannot find the directory for sessions: {t}",
            .{err},
        ) else null,
    };
    if (flags.session != .none) {
        const root = sessions_root.?;
        const dir = session_dirs.openDir(
            io,
            root,
            cwd,
        ) catch |err| fail("cannot open the directory for sessions below {s}: {t}", .{ root, err });
        session_dir = dir;
        const wanted: ?[]const u8 = switch (flags.session) {
            .none => unreachable,
            .new => null,
            .id => |id| id,
            .last_used => id: {
                const last = session_dirs.lastUsed(
                    gpa,
                    io,
                    dir,
                ) catch |err| fail("cannot read the sessions of this directory: {t}", .{err});
                new_id = last orelse fail("this directory has no session to continue", .{});
                break :id &new_id;
            },
        };
        if (wanted) |id| {
            var damage: Journal.Damage = .{};
            earlier = journal.open(gpa, io, dir, id, &damage) catch |err| switch (err) {
                error.WouldBlock => fail("session {s} is already in use", .{id}),
                error.Invalid, error.UnsupportedVersion => {
                    const name = try arena.print("{s}{s}", .{ id, Journal.extension });
                    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                    const path = if (dir.realPath(
                        io,
                        &path_buffer,
                    )) |len| try std.Io.Dir.path.join(arena, &.{ path_buffer[0..len], name }) else |_| name;
                    fail("cannot continue session {s}: line {d} of {s} is {s}; jig did not change the file", .{
                        id,
                        damage.line,
                        path,
                        if (err == error.Invalid) "not valid" else "from a newer jig",
                    });
                },
                else => fail("cannot continue session {s}: {t}", .{ id, err }),
            };
            session_id = try arena.dupe(u8, id);
        } else {
            new_id = Journal.newId(io);
            journal.createDeferred(gpa, io, dir, &new_id, cwd) catch |err| fail(
                "cannot start a session file: {t}",
                .{err},
            );
            session_id = &new_id;
        }
    }
    if (flags.session == .none) {
        new_id = Journal.newId(io);
        session_id = &new_id;
        journal.createMemory(gpa, io, cwd) catch fail("cannot start the session in memory", .{});
    }
    logging.setContext(io, "core", session_id);
    logging.writeFileOnly(.info, .core, "start cwd={s}", .{cwd});
    // The core takes ownership of the file in `runCore`.
    var file_kept = true;
    defer if (file_kept) {
        journal.close();
        gpa.destroy(journal);
    };
    const spill = if (session_dir) |dir| spillFor(arena, io, dir, session_id) catch |err|
        fail("cannot find the directory for sessions: {t}", .{err}) else null;

    const agent_dirs = try agents.defaults(arena, init.environ_map, config_dir);
    const found_agents = try findAgents(arena, io, init.environ_map, cwd, agent_dirs, settings.agents);
    for (found_agents.notices) |text| try problems.append(arena, .{ .source = .agents, .text = text });

    // A flag wins over the session, and the session over the default agent.
    const root_agent = found_agents.root;
    var name: []const u8 = root_agent.model orelse "";
    catalogs.model = name;
    var level = root_agent.thinking orelse models.default_level;
    var root_cwd: ?[]const u8 = null;
    if (earlier) |earlier_session| {
        if (earlier_session.selection) |selection| {
            level = selection.level;
            if (flags.model == null) try catalogs.addPending(arena, &loaded, selection.model);
            if (models.indexOf(loaded.models, selection.model) != null or isFake(selection.model)) {
                name = try arena.dupe(u8, selection.model);
            } else {
                try events.append(
                    arena,
                    .{
                        .kind = .err,
                        .text = try arena.print("the model {s} of the session is not known", .{selection.model}),
                    },
                );
            }
        }
        if (earlier_session.cwd) |path| {
            root_cwd = try arena.dupe(u8, path);
        }
    }
    name = flags.model orelse name;
    level = flags.level orelse level;
    try catalogs.addPending(arena, &loaded, name);
    const entries = try entriesFor(arena, &loaded, name);
    catalogs.fake = entries.len > loaded.models.len;
    const started = try startModel(arena, &loaded, entries, name);
    if (started.notice) |text| try events.append(arena, .{ .kind = .err, .text = text });
    const catalog_waits = for (try catalogs.waiting(arena)) |provider| {
        if (loaded.provider(provider) != null) break true;
    } else false;
    if (started.model == null and !catalog_waits) {
        try problems.append(
            arena,
            .{
                .source = .models,
                .text = "no model can be used; give a provider its key, or add a provider in init.lua",
            },
        );
    }

    const sandboxed = sandbox.supported and settings.sandbox != null;
    const runtime_dir: ?runtime.Runtime = runtime.Runtime.create(
        gpa,
        arena,
        io,
        init.environ_map,
        session_id,
        if (sandboxed) .{ .program = exe, .name = sandbox.launcher_name } else null,
    ) catch |err| runtime: {
        if (sandboxed) fail("cannot pin the sandbox launcher: {t}", .{err});
        try problems.append(arena, .{
            .source = .sandbox,
            .text = try arena.print("other UIs cannot connect: cannot make the runtime directory: {t}", .{err}),
        });
        break :runtime null;
    };
    defer if (runtime_dir) |staged| runtime.removeRoot(io, staged.root);
    var shim_set: ?*shims.Shims = null;
    defer if (shim_set) |set| set.destroy();
    var limits = try sandboxFor(gpa, arena, io, .{
        .cwd = cwd,
        .runtime = runtime_dir,
        .environ = init.environ_map,
        .specs = if (settings.sandbox) |spec| try arena.dupe(sandbox.Spec, &.{spec}) else &.{},
        .judge = if (host) |found| found.judge() else null,
        .sessions_root = sessions_root,
        .output = if (spill) |found| found.path else null,
    }, &problems, &shim_set);
    defer if (limits) |found| if (found.watch) |watch| watch.stop();
    const auth_path: ?[]const u8 = auth.filePath(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    const servers: ?*mcp.Servers = if (settings.mcp.len > 0)
        try mcp.Servers.init(gpa, io, settings.mcp, init.environ_map, .{
            .auth_path = auth_path,
            .cwd = cwd,
            .sandbox = if (limits) |*found| found else null,
        })
    else
        null;
    defer if (servers) |found| found.deinit();
    if (servers) |found| registry.dynamic = found.dynamic();
    const skill_dirs = try resources.expand(arena, init.environ_map, cwd, settings.resources.skills);
    var skill_cache: FileCache = .{ .gpa = gpa };
    defer skill_cache.deinit();
    const found_skills = try skills.find(arena, io, &skill_cache, skill_dirs);
    for (found_skills.notices) |text| try problems.append(arena, .{ .source = .skills, .text = text });

    var context_cache: FileCache = .{ .gpa = gpa };
    defer context_cache.deinit();
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = cwd,
        .config_dir = config_dir,
        .context = settings.resources.context,
        .context_cache = &context_cache,
        .skills = skill_dirs,
        .skill_cache = &skill_cache,
        .agents = try agents.section(arena, found_agents.definitions),
        .docs = if (docs_dir) |path| try docs.section(arena, path) else "",
        .sandbox = if (limits) |found| try found.policy.describe(arena) else "",
    };
    agent_kinds.definitions = found_agents.definitions;
    agent_kinds.root_agent = found_agents.root;
    var replacer: Replacer = .{
        .io = io,
        .arena = arena,
        .exe = exe,
        .args = own_args,
        .stdio = .init(flags.stdio),
    };

    var fake: if (allow_fake) fake_provider.Fake else void = if (allow_fake) .{ .io = io, .cwd = cwd } else {};
    var session_env: SessionEnv = .{
        .gpa = gpa,
        .io = io,
        .environ = init.environ_map,
        .limits = if (limits) |*found| found else null,
        .prompt_source = &prompt_source,
        .skill_specs = settings.resources.skills,
        .agent_dirs = agent_dirs,
        .agent_settings = settings.agents,
        .spill = if (spill) |found| found.path else null,
    };
    defer session_env.deinit();
    var table: std.ArrayList(Core.NamedProvider) = .empty;
    if (allow_fake and entries.len > loaded.models.len) {
        try table.append(arena, .{ .name = config.fake_provider, .provider = fake.asProvider() });
    }
    var auth_commands = try auth.Commands.init(
        gpa,
        io,
        init.environ_map,
        settings.auth,
        loaded.providers,
        .fromSeconds(30),
    );
    defer auth_commands.deinit();
    catalogs.auth_commands = &auth_commands;

    const clients = try arena.alloc(http_provider.Http, loaded.providers.len);
    var opened: usize = 0;
    defer for (clients[0..opened]) |*client| client.deinit();
    for (loaded.providers, clients) |provider, *client| {
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (provider.headers) |header| {
            try headers.append(arena, .{ .name = header.name, .value = header.value });
        }
        client.* = try .init(gpa, io, .{
            .url = provider.url,
            .token = provider.token,
            .pending_token = auth_commands.find(provider.name),
            .credential_header = provider.credential_header,
            .headers = headers.items,
            .session_header = provider.session_header,
            .ssl_cert_file = init.environ_map.get("SSL_CERT_FILE"),
        });
        opened += 1;
        try table.append(arena, .{ .name = provider.name, .provider = client.asProvider() });
    }

    file_kept = false;
    try runCore(init, .{
        .replacer = &replacer,
        .auth_commands = if (auth_commands.entries.len > 0) &auth_commands else null,
        .catalogs = if (catalogs.states.len > 0) &catalogs else null,
        .models = entries,
        .model = started.model,
        .level = level,
        .providers = table.items,
        .registry = &registry,
        .host = host,
        .shim_set = shim_set,
        .runtime = runtime_dir,
        .stdio = flags.stdio,
        .problems = problems.items,
        .events = events.items,
        .cwd = cwd,
        .sandbox = if (limits) |*found| found else null,
        .environ = if (limits) |*found| try commandEnviron(
            arena,
            init.environ_map,
            &found.policy,
            if (shim_set) |set| set.bin else null,
        ) else init.minimal.environ,
        .prompt = &prompt_source,
        .session_id = session_id,
        .places = session_env.builder(),
        .journal = journal,
        .earlier = &earlier,
        .root_cwd = root_cwd,
        .compaction = settings.compaction,
        .limits = settings.limits,
        .lua = settings.lua,
        .servers = servers,
        .session_dir = session_dir,
        .spill = spill,
        .agents = &agent_kinds,
    });
    if (session_dir) |dir| Journal.compressSession(gpa, io, dir, session_id) catch |err| {
        logging.writeFileOnly(.err, .core, "cannot compress the session: {t}", .{err});
    };
}

/// Where the calls of session `id` in `dir` keep long output.
fn spillFor(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, id: []const u8) !tools.Context.Spill {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sub_path = try std.Io.Dir.path.join(arena, &.{ id, "output" });
    const path = try std.Io.Dir.path.join(arena, &.{ buffer[0..try dir.realPath(io, &buffer)], sub_path });
    return .{ .dir = dir, .sub_path = sub_path, .path = path };
}

/// The agents in the files of `dirs`, with the fields that `set` names.
fn findAgents(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    dirs: []const []const u8,
    set: []const agents.Named,
) !agents.Found {
    const found = try agents.find(arena, io, try resources.expand(arena, environ, cwd, dirs));
    return agents.resolve(arena, found, set);
}

const SandboxInputs = struct {
    cwd: []const u8,
    runtime: ?runtime.Runtime,
    environ: *const std.process.Environ.Map,
    /// What `init.lua` asked for. None means no sandbox.
    specs: []const sandbox.Spec,
    /// Runs the entries of the commands that are functions.
    judge: ?shims.Judge = null,
    /// Root sessions directory, readable by default at `.base` rank so users can override it.
    sessions_root: ?[]const u8 = null,
    /// The directory of the long output of the session.
    output: ?[]const u8 = null,
};

/// The limits of the agent, from `init.lua` alone, or null when it set none.
/// Problems go to `problems`. When commands have their own rules, makes
/// their shims in `shim_set`.
fn sandboxFor(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    inputs: SandboxInputs,
    problems: *std.ArrayList(Core.Problem),
    shim_set: *?*shims.Shims,
) !?sandbox.Sandbox {
    if (inputs.specs.len == 0) {
        return null;
    }
    var rules: std.ArrayList([]const u8) = .empty;
    const closed: []const []const u8 = if (auth.filePath(
        arena,
        inputs.environ,
    )) |path| try arena.dupe([]const u8, &.{path}) else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => &.{},
    };
    var places: sandbox.Places = .{ .cwd = inputs.cwd, .home = inputs.environ.get("HOME"), .closed = closed };
    if (inputs.output) |path| places.readable = try arena.dupe([]const u8, &.{path});
    const base_specs: []const sandbox.Spec = if (inputs.sessions_root) |root| blk: {
        const default_sessions: sandbox.Spec = .{ .read = .{ .allow = try arena.dupe([]const u8, &.{root}) } };
        break :blk try std.mem.concat(arena, sandbox.Spec, &.{ &.{default_sessions}, inputs.specs });
    } else inputs.specs;
    var commands: []const sandbox.Command = &.{};
    for (inputs.specs) |spec| commands = try std.mem.concat(arena, sandbox.Command, &.{ commands, spec.commands });
    // Protect other cores that share the same runtime parent.
    if (inputs.runtime) |staged| places.sealed = try arena.dupe([]const u8, &.{std.Io.Dir.path.dirname(staged.root).?});
    var policy = try sandbox.build(arena, io, base_specs, places, &rules);
    for (rules.items) |text| try problems.append(arena, .{ .source = .sandbox_rules, .text = text });
    if (!sandbox.supported) {
        try problems.append(
            arena,
            .{
                .source = .sandbox,
                .kind = .info,
                .text = "this system has no sandbox for commands yet; the limits hold only for read, write and edit",
            },
        );
        return .{ .policy = policy, .cwd = inputs.cwd, .specs = base_specs, .places = places };
    }
    const staged = inputs.runtime.?;
    const calls = try arena.create(sandbox.Calls);
    calls.* = .{};
    if (commands.len > 0) {
        const dir = staged.root;
        const resolved = try resolveShims(
            arena,
            io,
            inputs.cwd,
            inputs.environ.get("PATH") orelse "",
            &policy,
            commands,
            problems,
        );
        const base_policy = try arena.create(sandbox.Policy);
        base_policy.* = policy;
        const policies = try arena.create(shims.Policies);
        policies.* = .{
            .io = io,
            .base = base_specs,
            .commands = commands,
            .places = places,
            .root = dir,
            .bin = try std.Io.Dir.path.join(arena, &.{ dir, "bin" }),
            .env = inputs.environ,
            .base_policy = base_policy,
            .judge = inputs.judge,
            .calls = calls,
        };
        if (shims.Shims.create(gpa, io, staged, policies.bin, resolved.names, policies.decider())) |set| {
            shim_set.* = set;
            policy.shims = set.bin;
            policy.blocked_exec = resolved.blocked_exec;
        } else |err| {
            try problems.append(
                arena,
                .{
                    .source = .sandbox,
                    .text = try arena.print(
                        "the sandbox commands get no command rules: cannot make their shims in {s}: {t}",
                        .{ dir, err },
                    ),
                },
            );
        }
    }
    policy.hidden_sockets = try arena.dupe([]const u8, &.{staged.root});
    const profile = try policy.profile(arena);
    const watch = denials.Watch.start(gpa, io) catch |err| watch: {
        try problems.append(
            arena,
            .{
                .source = .sandbox,
                .text = try arena.print(
                    "the results of commands do not say what the sandbox denied: cannot read the system log: {t}",
                    .{err},
                ),
            },
        );
        break :watch null;
    };
    return .{
        .policy = policy,
        .cwd = inputs.cwd,
        .specs = base_specs,
        .places = places,
        .launcher = staged.launcher.?,
        .profile = profile,
        .watch = watch,
        .calls = calls,
        .hints = if (shim_set.*) |set| @as(*shims.Policies, @ptrCast(@alignCast(set.decider.ctx))).hints() else null,
    };
}

const ResolvedShims = struct {
    names: []const []const u8,
    blocked_exec: []const []const u8,
};

fn resolvePathOrKeep(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    return sandbox.resolve(arena, io, cwd, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => path,
    };
}

/// Resolves the symlink's parent directory without following the final component,
/// so a symlink inside a symlinked writable directory still matches write rules.
fn resolveLinkParent(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    const dir = std.Io.Dir.path.dirname(path) orelse return path;
    const real_dir = try resolvePathOrKeep(arena, io, cwd, dir);
    return std.Io.Dir.path.join(arena, &.{ real_dir, std.Io.Dir.path.basename(path) });
}

fn resolveShims(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path_env: []const u8,
    policy: *const sandbox.Policy,
    commands: []const sandbox.Command,
    problems: *std.ArrayList(Core.Problem),
) std.mem.Allocator.Error!ResolvedShims {
    var names: std.ArrayList([]const u8) = .empty;
    var blocked: std.ArrayList([]const u8) = .empty;
    for (commands) |command| {
        const matches = try shims.findAll(arena, io, path_env, command.name);
        if (command.decision != .deny) {
            if (matches.len == 0) continue;
            const path = matches[0];
            const link_path = try resolveLinkParent(arena, io, cwd, path);
            const real = try resolvePathOrKeep(arena, io, cwd, path);
            // A writable binary or symlink would grant the command's elevated rules to agent-written code.
            if (policy.allows(.write, link_path) or policy.allows(.write, real)) {
                try problems.append(arena, .{
                    .source = .sandbox,
                    .text = try arena.print(
                        "the sandbox can write {s}, so {s} gets no command rules",
                        .{ if (policy.allows(.write, real)) real else link_path, command.name },
                    ),
                });
                continue;
            }
        }
        try names.append(arena, command.name);
        for (matches) |path| {
            const real = try resolvePathOrKeep(arena, io, cwd, path);
            const duplicate = for (blocked.items) |known| {
                if (std.mem.eql(u8, known, real)) break true;
            } else false;
            if (!duplicate) try blocked.append(arena, real);
        }
    }
    return .{ .names = names.items, .blocked_exec = blocked.items };
}

/// The environment of commands: the variables that the policy lets through,
/// with the shims first on PATH.
fn commandEnviron(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    policy: *const sandbox.Policy,
    bin: ?[]const u8,
) !std.process.Environ {
    const dir = bin orelse return sandbox.environ(arena, env, policy);
    var copy = try env.clone(arena);
    const path = env.get("PATH") orelse "";
    try copy.put("PATH", if (path.len == 0) dir else try arena.print("{s}:{s}", .{ dir, path }));
    return sandbox.environ(arena, &copy, policy);
}

/// Execs the binary at this executable's path in place, keeping standard
/// streams open so the new core continues reading the client's requests.
const Replacer = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    exe: []const u8,
    /// The arguments of this core.
    args: []const []const u8,
    /// Reads on when the restart fails.
    end: ?*remote.CoreEnd = null,
    /// The core has a client on standard input and output.
    /// Whether a live stdio peer is still connected. Cleared once `serveUntilHangup`
    /// returns so a core kept alive by socket UIs restarts without `--stdio`.
    stdio: std.atomic.Value(bool) = .init(false),

    fn hook(self: *Replacer) Core.Restart {
        return .{ .ctx = self, .run = run, .pause = pause, .cancel = cancel };
    }

    fn pause(ctx: *anyopaque) void {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        if (self.end) |end| end.pauseReading();
    }

    fn cancel(ctx: *anyopaque) void {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        if (self.end) |end| end.readOn();
    }

    fn run(ctx: *anyopaque, session_id: []const u8, model: ?[]const u8, level: models.Level) anyerror {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        defer if (self.end) |end| end.readOn();
        const selected: ?Selected = if (model) |name| .{ .model = name, .level = level } else null;
        const start: []const []const u8 = if (self.stdio.load(.acquire))
            &.{ self.exe, "serve", "--stdio" }
        else
            &.{ self.exe, "serve" };
        const argv = try argsOf(self.arena, start, self.args, session_id, selected);
        return std.process.replace(self.io, .{ .argv = argv });
    }
};

/// Tracks catalog-backed providers: cached models at startup followed by live
/// fetches while the core runs.
const Catalogs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    host: ?*extension.Host,
    /// As `init.lua` set them, without the models of their catalogs.
    given: []const config.ProviderEntry,
    /// The providers with the models of the copies, for `config.build`.
    merged: []config.ProviderEntry,
    credentials: []const config.Credential,
    /// The model of a session whose model a new list of models drops.
    model: []const u8 = "",
    /// For each entry of `given` with a catalog.
    states: []State,
    /// Set before the core starts.
    loaded: *const config.Config = undefined,
    /// Background auth commands to wait on before fetching a provider's catalog.
    auth_commands: ?*auth.Commands = null,
    /// The models that stand for those that have not come yet.
    pending: std.ArrayList(models.Entry) = .empty,
    /// The fake model comes after the others.
    fake: bool = false,
    /// Holds each list of models that the core gets, until the core ends.
    /// Only the task that refreshes uses it.
    kept: std.heap.ArenaAllocator,

    const State = struct {
        /// An index in `given`.
        index: usize,
        /// Null without a place for the copy.
        path: ?[]const u8,
        etag: ?[]const u8 = null,
        /// Null until a copy or the server provides them.
        remote: ?[]const config.Model = null,
        /// The models came from a copy at the start.
        copied: bool = false,
    };

    const timeout: std.Io.Duration = .fromSeconds(30);

    /// Reads the copy of each catalog. Problems go to `notices`.
    fn init(
        self: *Catalogs,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        host: ?*extension.Host,
        settings: *const extension.Host.Settings,
        credentials: []const config.Credential,
        notices: *std.ArrayList(protocol.Notice),
    ) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .host = host,
            .given = settings.providers,
            .merged = try arena.dupe(config.ProviderEntry, settings.providers),
            .credentials = credentials,
            .states = &.{},
            .kept = .init(gpa),
        };
        var states: std.ArrayList(State) = .empty;
        for (self.given, self.merged, 0..) |entry, *merged, index| {
            const source = entry.catalog orelse continue;
            if (std.mem.findAny(u8, entry.name, "/\\") != null or std.mem.find(u8, entry.name, "..") != null) {
                try notices.append(
                    arena,
                    .{
                        .kind = .err,
                        .text = try arena.print(
                            "the catalog of {s} is not used: the name of its provider cannot name a file",
                            .{entry.name},
                        ),
                    },
                );
                continue;
            }
            var state: State = .{ .index = index, .path = catalog.cachePath(
                arena,
                env,
                entry.name,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoHome => null,
            } };
            if (state.path) |path| if (try catalog.load(arena, io, path)) |cached| {
                var reason: []const u8 = "";
                if (self.parse(arena, source.parse, cached.body, &reason)) |parsed| {
                    if (parsed.cut) try notices.append(
                        arena,
                        .{ .kind = .err, .text = try cutText(arena, entry.name) },
                    );
                    state.remote = parsed.list;
                    state.etag = cached.etag;
                    state.copied = true;
                    merged.models = try catalog.merge(arena, entry.models, parsed.list);
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => try notices.append(
                        arena,
                        .{
                            .kind = .err,
                            .text = try arena.print(
                                "the copy of the catalog of {s} cannot be read: {s}",
                                .{ entry.name, reason },
                            ),
                        },
                    ),
                }
            };
            try states.append(arena, state);
        }
        self.states = states.items;
    }

    fn deinit(self: *Catalogs) void {
        self.kept.deinit();
        self.* = undefined;
    }

    /// The names of the providers whose catalog has no copy.
    fn waiting(self: *const Catalogs, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.states) |state| if (state.remote == null) try names.append(arena, self.given[state.index].name);
        return names.items;
    }

    /// Adds a model that stands for `name` to `loaded` when the catalog of
    /// its provider has not come yet.
    fn addPending(self: *Catalogs, arena: std.mem.Allocator, loaded: *config.Config, name: []const u8) !void {
        const entry = pendingModel(loaded, try self.waiting(arena), name) orelse return;
        try self.pending.append(arena, entry);
        loaded.models = try std.mem.concat(arena, models.Entry, &.{ loaded.models, &.{entry} });
    }

    /// The models of a catalog, at most `catalog.max_models` of them.
    const Parsed = struct { list: []const config.Model, cut: bool };

    fn parse(
        self: *Catalogs,
        arena: std.mem.Allocator,
        function: ?i32,
        body: []const u8,
        reason: *[]const u8,
    ) error{ Invalid, OutOfMemory }!Parsed {
        const list = if (function != null and self.host != null)
            try self.host.?.parseCatalog(arena, function.?, body, reason)
        else
            try catalog.parseOpenAi(arena, body, reason);
        return .{ .list = list[0..@min(list.len, catalog.max_models)], .cut = list.len > catalog.max_models };
    }

    fn cutText(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return arena.print(
            "the catalog of {s} has more than {d} models; jig keeps the first {d}",
            .{ name, catalog.max_models, catalog.max_models },
        );
    }

    /// Fetches each provider catalog (uncached providers first) and pushes
    /// updated model lists to the core.
    fn run(self: *Catalogs, core: *Core) void {
        var client: http_client.Client = .{
            .allocator = self.gpa,
            .io = self.io,
            .ssl_cert_file = self.env.get("SSL_CERT_FILE"),
        };
        defer client.deinit();
        for ([_]bool{ false, true }) |copied| for (self.states) |*state| {
            if (state.copied != copied) continue;
            self.refresh(core, &client, state) catch |err| switch (err) {
                error.Canceled => return,
                error.OutOfMemory => return self.abandon(core, "out of memory"),
            };
        };
    }

    /// Ends the wait for each catalog that has not come, because none will.
    fn abandon(self: *Catalogs, core: *Core, reason: []const u8) void {
        const notify = core.notifier();
        var buffer: [256]u8 = undefined;
        {
            self.pending.lockPointers();
            defer self.pending.unlockPointers();
            for (self.pending.items) |entry| {
                notify.send(
                    notify.ctx,
                    .err,
                    std.mem.print(
                        &buffer,
                        "the catalog of {s} could not be fetched: {s}; it has no models yet",
                        .{ entry.provider, reason },
                    ) catch "a catalog could not be fetched",
                );
            }
        }
        // ziglint-ignore: Z026
        self.publish(core, null) catch {};
    }

    fn refresh(
        self: *Catalogs,
        core: *Core,
        client: *http_client.Client,
        state: *State,
    ) error{ OutOfMemory, Canceled }!void {
        const name = self.given[state.index].name;
        var request = (self.loaded.provider(name) orelse return).catalog.?;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const notify = core.notifier();
        const first = state.remote == null;
        const after = if (first) "it has no models yet" else "using the copy";
        if (first) core.catalogProgress(.{ .loading = null });
        defer if (first) core.catalogProgress(.idle);

        if (self.auth_commands) |commands| if (commands.find(name)) |pending| {
            switch (try pending.wait(self.io)) {
                .token => |tok| if (request.credential_header) |placement| {
                    request.credential = .{
                        .name = placement.name,
                        .value = if (placement.scheme) |scheme|
                            try scratch.print("{s} {s}", .{ scheme, tok })
                        else
                            tok,
                    };
                },
                .problem => return if (first) self.publish(core, name) else {},
            }
        };

        var reason: []const u8 = "";
        const fetched = catalog.fetch(
            client,
            scratch,
            self.io,
            request,
            state.etag,
            if (first) .{ .ctx = core, .report = report } else null,
            timeout,
            &reason,
        ) catch |err| switch (err) {
            error.Failed => {
                notify.send(
                    notify.ctx,
                    .err,
                    try scratch.print("the catalog of {s} could not be fetched: {s}; {s}", .{ name, reason, after }),
                );
                return if (first) self.publish(core, name) else {};
            },
            else => |e| return e,
        };
        const got = switch (fetched) {
            .not_modified => return,
            .new => |got| got,
        };
        const parsed = self.parse(self.kept.allocator(), request.parse, got.body, &reason) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                notify.send(
                    notify.ctx,
                    .err,
                    try scratch.print("the catalog of {s} cannot be read: {s}; {s}", .{ name, reason, after }),
                );
                return if (first) self.publish(core, name) else {};
            },
        };
        if (parsed.cut) notify.send(notify.ctx, .err, try cutText(scratch, name));
        state.remote = parsed.list;
        if (state.path) |path| catalog.save(scratch, self.io, path, got) catch |err| {
            notify.send(
                notify.ctx,
                .err,
                try scratch.print("cannot keep a copy of the catalog of {s}: {t}", .{ name, err }),
            );
        };
        try self.publish(core, name);
    }

    fn report(ctx: *anyopaque, percent: u8) void {
        const core: *Core = @ptrCast(@alignCast(ctx));
        core.catalogProgress(.{ .loading = percent });
    }

    /// Publishes the combined model list to the core. Marks `done` (or all
    /// providers if null) as no longer pending.
    fn publish(self: *Catalogs, core: *Core, done: ?[]const u8) error{OutOfMemory}!void {
        const arena = self.kept.allocator();
        var index: usize = 0;
        while (index < self.pending.items.len) {
            if (done == null or std.mem.eql(
                u8,
                self.pending.items[index].provider,
                done.?,
            )) _ = self.pending.orderedRemove(index) else index += 1;
        }
        const entries = try arena.dupe(config.ProviderEntry, self.given);
        for (self.states) |state| if (state.remote) |list| {
            entries[state.index].models = try catalog.merge(arena, self.given[state.index].models, list);
        };
        const built = try config.build(
            arena,
            .{ .providers = entries, .credentials = self.credentials },
            self.env,
        );
        const list = try std.mem.concat(
            arena,
            models.Entry,
            &.{ built.models, self.pending.items, if (self.fake) &.{fake_model} else &.{} },
        );
        core.replaceModels(list, try models.fullNames(arena, list), self.model);
    }
};

/// Startup inputs for a core instance.
const CoreSetup = struct {
    replacer: *Replacer,
    /// Resolves command-backed provider credentials once the core starts.
    auth_commands: ?*auth.Commands = null,
    /// Refreshes the models while the core runs.
    catalogs: ?*Catalogs = null,
    models: []const models.Entry,
    model: ?usize,
    level: models.Level,
    providers: []const Core.NamedProvider,
    registry: *const Registry,
    /// The Lua of the user, when there is an `init.lua`.
    host: ?*extension.Host,
    /// The shims of the commands with command rules, when there are any.
    shim_set: ?*shims.Shims = null,
    runtime: ?runtime.Runtime = null,
    /// The core has a client on standard input and output, so it ends once
    /// no client is connected. Without one it runs until a stop.
    stdio: bool = false,
    problems: []const Core.Problem,
    events: []const protocol.Notice,
    cwd: []const u8,
    sandbox: ?*const sandbox.Sandbox = null,
    /// The environment of the commands.
    environ: std.process.Environ,
    /// Inputs used to assemble the `jig` system prompt section.
    prompt: *const system_prompt.Source,
    session_id: []const u8,
    places: ?Place.Builder = null,
    journal: ?*Journal,
    earlier: *?Journal.Loaded,
    /// The root agent's last directory in the session that it resumes.
    root_cwd: ?[]const u8 = null,
    compaction: compaction.Settings = .{},
    limits: agents.Limits = .{},
    lua: tools.lua.Limits = .{},
    /// The MCP servers, which connect once the core runs.
    servers: ?*mcp.Servers = null,
    /// The directory of the session files. Null when the session is not recorded.
    session_dir: ?std.Io.Dir = null,
    /// Where calls keep long output. Null when the session is not recorded.
    spill: ?tools.Context.Spill = null,
    /// Child agent definitions served by `agent__spawn` once running.
    agents: ?*tools.agent.Agents = null,
};

/// Serves the client on the other side of the standard streams until the input ends.
fn runCore(init: std.process.Init, options: CoreSetup) !void {
    const io = init.io;
    const policies: ?*shims.Policies = if (options.shim_set) |set| @ptrCast(@alignCast(set.decider.ctx)) else null;
    // Ends the jobs that still run when the core ends, after the core stops receiving their reports.
    var jobs: tools.Jobs = .init(init.gpa, io);
    defer jobs.deinit();
    const resume_run = if (options.earlier.*) |loaded_session| loaded_session.resume_run else false;
    const core = try Core.init(init.gpa, io, .{
        .environ = options.environ,
        .sandbox = options.sandbox,
        .jobs = &jobs,
        .providers = options.providers,
        .base_prompt = system_prompt.base,
        .prompt = options.prompt,
        .registry = options.registry,
        .agents = options.agents,
        .models = options.models,
        .model = options.model,
        .level = options.level,
        .cwd = options.cwd,
        .session_id = options.session_id,
        .title = if (options.earlier.*) |loaded_session| loaded_session.title orelse "" else "",
        .places = options.places,
        .journal = options.journal,
        .session_dir = options.session_dir,
        .spill = options.spill,
        .history = if (options.earlier.*) |loaded_session| loaded_session.history else .empty,
        .used = if (options.earlier.*) |loaded_session| loaded_session.used else .{},
        .last_request = if (options.earlier.*) |loaded_session| loaded_session.last_request else null,
        .restart = options.replacer.hook(),
        .problems = options.problems,
        .events = options.events,
        .vars = if (options.host) |host| &host.vars else null,
        .caller = if (options.host) |host| host.caller() else null,
        .compaction = options.compaction,
        .limits = options.limits,
        .lua = options.lua,
        .ends_alone = options.stdio,
    });
    if (options.earlier.*) |*loaded_session| {
        loaded_session.history = .empty;
        loaded_session.deinit(init.gpa);
        options.earlier.* = null;
    }
    defer core.deinit();
    if (options.root_cwd) |cwd| core.root.restoreCwd(cwd) catch |err| {
        const text = try init.arena.allocator().print(
            "cannot work in {s}, the last directory of the session: {t}",
            .{ cwd, err },
        );
        core.sendNotice(.err, text);
    };
    // Lua finalizers can still run when the host ends, after the core.
    defer if (options.host) |host| {
        host.stopTimers();
        host.sink = null;
        host.core = .{};
        host.jobs = null;
    };
    if (policies) |found| found.asker = .{ .ctx = core, .ask = confirmFor };
    defer if (policies) |found| {
        found.asker = null;
    };
    if (options.host) |host| {
        host.sink = core.notifier();
        host.core = .from(core);
        host.jobs = &jobs;
    }

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var log_buffer: [256]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var log = std.Io.File.stderr().writerStreaming(io, &log_buffer);
    var end: remote.CoreEnd = .{ .gpa = init.gpa, .io = io, .out = &out.interface, .log = &log.interface };
    if (options.stdio) {
        options.replacer.end = &end;
        core.on_ending = end.hangup();
    }

    if (options.agents) |kinds| kinds.spawner = core.spawner();
    defer if (options.agents) |kinds| {
        kinds.spawner = null;
    };
    try core.start();
    defer core.stop();
    if (options.host) |host| host.startTimers();
    defer if (options.host) |host| host.stopTimers();
    if (options.servers) |servers| servers.start(core.notifier());
    // Before the core stops, so that no server sends to a core that is gone.
    defer if (options.servers) |servers| servers.stop();
    if (options.auth_commands) |commands| commands.start(authFailure(core));
    var refresh: ?std.Io.Future(
        void,
    ) = if (options.catalogs) |catalogs| io.concurrent(Catalogs.run, .{ catalogs, core }) catch |err| no: {
        catalogs.abandon(core, @errorName(err));
        break :no null;
    } else null;
    defer if (refresh) |*task| task.cancel(io);
    // Stop auth commands first so any waiter in `Catalogs.run` wakes before `refresh.cancel`.
    defer if (options.auth_commands) |commands| commands.stop();
    var socket_ui: remote.SocketUi = .{ .core = core };
    const socket: ?*runtime.Socket = if (options.runtime) |runtime_dir| socket: {
        const decider = if (options.shim_set) |set| set.decider else null;
        break :socket runtime.Socket.listen(init.gpa, io, runtime_dir.root, decider, socket_ui.ui()) catch |err| {
            core.sendNotice(.err, try init.arena.allocator().print("other UIs cannot connect: {t}", .{err}));
            break :socket null;
        };
    } else null;
    // Before the core stops, so that no check or UI reaches a core that is gone.
    defer if (socket) |listening| listening.destroy();
    if (socket != null) if (options.runtime) |runtime_dir| {
        const path = try std.Io.Dir.path.join(init.arena.allocator(), &.{ runtime_dir.root, runtime.socket_name });
        try core.setSocketPath(path);
        if (options.host) |host| try host.setPath("socket", path);
    };

    if (!options.stdio) {
        if (socket == null) return error.NoSocket;
        if (resume_run) core.resumeRun();
        core.ending.waitUncancelable(io);
        return;
    }
    const link = try core.connect(end.sink(), end.hangup());
    var linked = true;
    defer if (linked) link.close();
    if (resume_run) core.resumeRun();
    try end.serveUntilHangup(&in.interface, link.requests());
    // The clients on the socket keep the core until they leave too.
    options.replacer.stdio.store(false, .release);
    link.close();
    linked = false;
    core.ending.waitUncancelable(io);
}

fn authFailure(core: *Core) auth.Commands.Failure {
    return .{ .ctx = core, .report = reportAuthFailure };
}

fn reportAuthFailure(ctx: *anyopaque, provider: []const u8, reason: []const u8) void {
    const core: *Core = @ptrCast(@alignCast(ctx));
    var buffer: [512]u8 = undefined;
    const text = std.mem.print(
        &buffer,
        "the provider {s} is not available: {s}",
        .{ provider, reason },
    ) catch "a provider is not available";
    core.sendNotice(.err, text);
}

/// One core connection kept open by the TUI during its run. While active, its
/// messages and end signal forward to the TUI; while in the background, its
/// connection stays open so the core keeps running, and any stray messages are
/// freed.
const SessionSlot = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *tui.Tui,
    lock: std.Io.Mutex = .init,
    active: bool = false,
    ended: bool = false,
    id: []const u8 = "",
    cwd: []const u8 = "",
    socket: ?[]const u8 = null,
    claim_parent: ?[]const u8 = null,
    child: *Child = undefined,

    fn create(gpa: std.mem.Allocator, io: std.Io, ui: *tui.Tui, socket: ?[]const u8) !*SessionSlot {
        const slot = try gpa.create(SessionSlot);
        errdefer gpa.destroy(slot);
        const sock: ?[]const u8 = if (socket) |path| try gpa.dupe(u8, path) else null;
        slot.* = .{ .gpa = gpa, .io = io, .ui = ui, .socket = sock };
        return slot;
    }

    fn deinitFields(self: *SessionSlot) void {
        self.gpa.free(self.id);
        self.gpa.free(self.cwd);
        if (self.socket) |path| self.gpa.free(path);
        self.gpa.destroy(self);
    }

    fn setActive(self: *SessionSlot, active: bool) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.active = active;
    }

    fn isEnded(self: *SessionSlot) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.ended;
    }

    fn updateIdentity(self: *SessionSlot, session: ?protocol.Session) void {
        const s = session orelse return;
        if (s.id.len > 0 and !std.mem.eql(u8, self.id, s.id)) {
            const copy = self.gpa.dupe(u8, s.id) catch return;
            self.gpa.free(self.id);
            self.id = copy;
        }
        if (s.cwd.len > 0 and !std.mem.eql(u8, self.cwd, s.cwd)) {
            const copy = self.gpa.dupe(u8, s.cwd) catch return;
            self.gpa.free(self.cwd);
            self.cwd = copy;
        }
    }

    fn deliverySink(self: *SessionSlot) protocol.Sink(protocol.Delivery, .blocking) {
        return .{ .ctx = self, .sendFn = forwardDelivery };
    }

    fn endSink(self: *SessionSlot) protocol.Sink([]const u8, .blocking) {
        return .{ .ctx = self, .sendFn = forwardEnd };
    }

    fn forwardDelivery(ctx: *anyopaque, delivery: protocol.Delivery) bool {
        const self: *SessionSlot = @ptrCast(@alignCast(ctx));
        const message = delivery.message;
        self.lock.lockUncancelable(self.io);
        const active = self.active;
        const claim_parent = if (message == .response and
            message.response.outcome == .result and
            message.response.outcome.result == .attach) self.claim_parent else null;
        if (claim_parent != null) self.claim_parent = null;
        self.lock.unlock(self.io);
        if (claim_parent) |parent| {
            const sid = message.response.outcome.result.attach.session.id;
            if (runtime.isSafeName(sid)) {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.mem.print(&buf, "{s}/{s}", .{ parent, sid })) |dir| {
                    if (runtime.readPid(self.io, dir)) |pid| self.child.claim(pid);
                } else |_| {}
            }
        }
        if (!active) {
            message.deinit(self.gpa);
            return true;
        }
        return self.ui.deliveries().send(delivery);
    }

    fn forwardEnd(ctx: *anyopaque, output: []const u8) bool {
        const self: *SessionSlot = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        self.ended = true;
        const active = self.active;
        self.lock.unlock(self.io);
        if (!active) {
            self.gpa.free(output);
            return true;
        }
        return self.ui.endSink().send(output);
    }
};

const SessionPool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *tui.Tui,
    sessions_root: ?[]const u8,
    runtime_parent: ?[]const u8,
    slots: std.ArrayList(*SessionSlot) = .empty,

    fn provider(self: *SessionPool) tui.Tui.SessionProvider {
        return .{ .ctx = self, .list = listSessions };
    }

    fn listSessions(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        all: bool,
        current_cwd: []const u8,
    ) anyerror![]session_list.Entry {
        const self: *SessionPool = @ptrCast(@alignCast(ctx));
        var known_buf: [1]session_list.Known = undefined;
        var known_len: usize = 0;
        if (self.ui.session) |session| if (session.id.len > 0) {
            known_buf[0] = .{
                .id = session.id,
                .cwd = session.cwd,
                .title = self.ui.rootTitle(),
                .state = .fromStatus(self.ui.rootStatus()),
            };
            known_len = 1;
        };
        const cwd_filter: ?[]const u8 = if (all or current_cwd.len == 0) null else current_cwd;
        return session_list.list(
            gpa,
            self.io,
            self.sessions_root,
            self.runtime_parent,
            cwd_filter,
            known_buf[0..known_len],
        );
    }

    fn findAlive(self: *SessionPool, id: []const u8) ?*SessionSlot {
        for (self.slots.items) |slot| {
            if (!slot.isEnded() and std.mem.eql(u8, slot.id, id)) return slot;
        }
        return null;
    }

    fn remove(self: *SessionPool, target: *SessionSlot, disconnect_only: bool) void {
        for (self.slots.items, 0..) |slot, idx| {
            if (slot == target) {
                _ = self.slots.orderedRemove(idx);
                break;
            }
        }
        target.setActive(false);
        if (disconnect_only) target.child.disconnect() else target.child.stop();
        target.deinitFields();
    }

    fn pruneDead(self: *SessionPool, keep: ?*SessionSlot) void {
        var idx: usize = 0;
        while (idx < self.slots.items.len) {
            const slot = self.slots.items[idx];
            if (slot != keep and slot.isEnded()) {
                _ = self.slots.orderedRemove(idx);
                slot.child.stop();
                slot.deinitFields();
                continue;
            }
            idx += 1;
        }
    }

    fn adoptBackground(self: *SessionPool, own_log: ?[]const u8, saved_slot: KeptSlot) !*SessionSlot {
        if (saved_slot.fd < 3) return error.InvalidFd;
        _ = std.c.fcntl(saved_slot.fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        const file: std.Io.File = .{ .handle = saved_slot.fd, .flags = .{ .nonblocking = false } };
        const slot = try SessionSlot.create(self.gpa, self.io, self.ui, saved_slot.socket);
        errdefer slot.deinitFields();
        if (saved_slot.id.len > 0) {
            slot.id = try self.gpa.dupe(u8, saved_slot.id);
        }
        if (saved_slot.cwd.len > 0) {
            slot.cwd = try self.gpa.dupe(u8, saved_slot.cwd);
        }
        slot.child = try Child.adopt(
            self.gpa,
            self.io,
            file,
            own_log,
            slot.deliverySink(),
            slot.endSink(),
        );
        if (saved_slot.pid != 0) slot.child.claim(saved_slot.pid);
        try self.slots.append(self.gpa, slot);
        return slot;
    }

    fn collectKeptSlots(
        self: *SessionPool,
        arena: std.mem.Allocator,
        active: *SessionSlot,
    ) !struct { slots: []const KeptSlot, files: []const std.Io.File } {
        self.pruneDead(active);
        var saved_slots: std.ArrayList(KeptSlot) = .empty;
        var files: std.ArrayList(std.Io.File) = .empty;
        if (active.socket == null) {
            try files.append(arena, active.child.connection);
        }
        for (self.slots.items) |slot| {
            if (slot == active or slot.isEnded()) continue;
            const pid: u32 = if (slot.child.process.id) |id| @intCast(id) else 0;
            try saved_slots.append(arena, .{
                .fd = slot.child.connection.handle,
                .pid = pid,
                .id = slot.id,
                .cwd = slot.cwd,
                .socket = slot.socket,
            });
            try files.append(arena, slot.child.connection);
        }
        return .{ .slots = saved_slots.items, .files = files.items };
    }

    const SlotSource = union(enum) {
        adopt: struct { connection: std.Io.File, socket: ?[]const u8, claim_parent: ?[]const u8 = null },
        spawn: struct {
            argv: []const []const u8,
            cwd: std.process.Child.Cwd,
            environ: *const std.process.Environ.Map,
        },
    };

    fn openSlot(self: *SessionPool, own_log: ?[]const u8, source: SlotSource) !*SessionSlot {
        const socket = switch (source) {
            .adopt => |a| a.socket,
            .spawn => null,
        };
        const slot = try SessionSlot.create(self.gpa, self.io, self.ui, socket);
        errdefer slot.deinitFields();
        slot.setActive(true);
        switch (source) {
            .adopt => |a| {
                slot.claim_parent = a.claim_parent;
                slot.child = try Child.adopt(
                    self.gpa,
                    self.io,
                    a.connection,
                    own_log,
                    slot.deliverySink(),
                    slot.endSink(),
                );
            },
            .spawn => |s| {
                slot.child = try Child.start(
                    self.gpa,
                    self.io,
                    s.argv,
                    s.cwd,
                    s.environ,
                    own_log,
                    slot.deliverySink(),
                    slot.endSink(),
                );
            },
        }
        try self.slots.append(self.gpa, slot);
        return slot;
    }

    fn disconnectAll(self: *SessionPool) void {
        {
            self.slots.lockPointers();
            defer self.slots.unlockPointers();
            for (self.slots.items) |slot| {
                slot.setActive(false);
                slot.child.disconnect();
                slot.deinitFields();
            }
        }
        self.slots.deinit(self.gpa);
    }
};

fn connectUnixSocket(io: std.Io, path: []const u8) ?std.Io.File {
    const attach: Attach = .{ .address = .{ .unix = path }, .args = &.{} };
    return attach.connect(io) catch null;
}

/// Runs the TUI with the core on `adopted`, or with this executable as a child
/// core process. Restarts the core when one ends while keeping a saved session
/// file. The core logs to `flags.log_file` or a private TUI log file. Returns
/// the active session ID and any failure reason, with the terminal restored.
const AttachSession = struct {
    id: []const u8,
    cwd: []const u8,
};

fn runUi(
    init: std.process.Init,
    ui_args: []const []const u8,
    flags: Flags,
    adopted: ?Adopted,
    attach_session: ?AttachSession,
) !Ending {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const saved = flags.session != .none;

    logging.configureProcess(arena, io, init.environ_map, .{
        .role = "tui",
        .stderr_mode = .off,
    });
    defer logging.setStderrMode(.errors_only);

    const kept_slots = takeKeptSlots(arena, init.environ_map);

    // A TUI that started again keeps the log of the TUI before it.
    const own_log = if (flags.log_file == null) logPath(gpa, arena, io, init.environ_map, adopted == null) else null;
    defer if (own_log) |path| runtime.removeRoot(io, std.Io.Dir.path.dirname(path).?);
    const args = if (own_log) |path| try std.mem.concat(
        arena,
        []const u8,
        &.{ ui_args, &.{ "--log-file", path } },
    ) else ui_args;

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    const initial_id = if (attach_session) |s| s.id else "";
    var core_args = try coreArgs(arena, exe, args, initial_id, null);
    var core_cwd: std.process.Child.Cwd = if (attach_session) |s| .{ .path = s.cwd } else .inherit;

    const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch null;
    const runtime_parent: ?[]const u8 = runtime.runtimeParent(arena, io, init.environ_map) catch null;

    const ui = try tui.Tui.init(gpa, io);
    defer ui.deinit();

    var pool: SessionPool = .{
        .gpa = gpa,
        .io = io,
        .ui = ui,
        .sessions_root = sessions_root,
        .runtime_parent = runtime_parent,
    };
    defer pool.disconnectAll();
    ui.sessions = pool.provider();

    try ui.open(init.environ_map);
    defer ui.close();

    const active_fd: ?std.posix.fd_t = if (adopted) |found| found.connection.handle else null;
    for (kept_slots) |saved_slot| {
        if (active_fd != null and saved_slot.fd == active_fd.?) continue;
        // ziglint-ignore: Z026
        _ = pool.adoptBackground(own_log, saved_slot) catch {};
    }

    const initial_conn = adopted orelse try liveCore(arena, io, init.environ_map, flags.session);
    var active: *SessionSlot = try pool.openSlot(own_log, if (initial_conn) |found|
        .{ .adopt = .{
            .connection = found.connection,
            .socket = found.socket,
            .claim_parent = if (found.socket == null) runtime_parent else null,
        } }
    else
        .{ .spawn = .{ .argv = core_args, .cwd = core_cwd, .environ = init.environ_map } });

    // Previous slot to fall back to if a newly opened switch target fails before answering attach.
    var fallback: ?*SessionSlot = null;
    // The last core ended soon after it started, so a new one would likely end too.
    var rapid = false;
    while (true) {
        const started = std.Io.Timestamp.now(io, .awake);
        const outcome = ui.run(active.child.sink()) catch |err| switch (err) {
            error.IncompatibleCore => return .{
                .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                .session_cwd = try sessionCwd(arena, ui.session),
                .failure = try stopReason(
                    arena,
                    "the core uses a different protocol version than this UI; restart jig",
                    "",
                    ui.pane.editor.slice(),
                ),
            },
            else => |other| return other,
        };
        active.updateIdentity(ui.session);
        // Complete once the core ended, unlike the output that the child still reads.
        const output = ui.end_reason orelse "";
        switch (outcome) {
            .quit => return .{
                .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                .session_cwd = try sessionCwd(arena, ui.session),
            },
            .restart => {
                const preserved = try pool.collectKeptSlots(arena, active);
                const address: Attach.Address = if (active.socket) |path|
                    .{ .unix = path }
                else
                    .{ .fd = active.child.connection.handle };
                const argv = try uiArgs(arena, exe, address, ui_args);
                const next_cwd = try sessionCwd(arena, ui.session);
                var next_env = try init.environ_map.clone(arena);
                if (preserved.slots.len > 0) {
                    try next_env.put(keep_slots_env, try encodeKeptSlots(arena, preserved.slots));
                } else {
                    _ = next_env.swapRemove(keep_slots_env);
                }
                ui.close();
                if (next_cwd.len > 0) {
                    if (std.Io.Dir.cwd().openDir(io, next_cwd, .{})) |dir| {
                        defer dir.close(io);
                        // ziglint-ignore: Z026
                        std.process.setCurrentDir(io, dir) catch {};
                    } else |_| {}
                }
                const err = replaceUi(io, argv, &next_env, preserved.files);
                const what = try arena.print("cannot restart the TUI: {t}", .{err});
                return .{
                    .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                    .session_cwd = next_cwd,
                    .failure = try stopReason(arena, what, "", ui.pane.editor.slice()),
                };
            },
            .new_session => {
                fallback = active;
                active.setActive(false);
                pool.pruneDead(active);
                const next_cwd: std.process.Child.Cwd = if (active.cwd.len > 0)
                    .{ .path = try arena.dupe(u8, active.cwd) }
                else
                    .inherit;
                const next_args = try coreArgs(arena, exe, args, "", null);
                active = pool.openSlot(own_log, .{ .spawn = .{
                    .argv = next_args,
                    .cwd = next_cwd,
                    .environ = init.environ_map,
                } }) catch {
                    active.setActive(true);
                    fallback = null;
                    continue;
                };
                rapid = false;
            },
            .switch_session => {
                const target = ui.takeSwitchTarget() orelse continue;
                defer target.deinit(gpa);
                fallback = active;
                active.setActive(false);
                pool.pruneDead(active);
                if (pool.findAlive(target.id)) |existing| {
                    existing.setActive(true);
                    active = existing;
                    rapid = false;
                    continue;
                }
                const live_sock: ?[]const u8 = target.socket orelse if (runtime_parent) |parent|
                    try runtime.liveSocket(arena, io, parent, target.id)
                else
                    null;
                if (live_sock) |path| if (connectUnixSocket(io, path)) |conn| {
                    active = pool.openSlot(own_log, .{ .adopt = .{ .connection = conn, .socket = path } }) catch {
                        active.setActive(true);
                        fallback = null;
                        continue;
                    };
                    rapid = false;
                    continue;
                };
                const next_cwd: std.process.Child.Cwd = if (target.cwd.len > 0)
                    .{ .path = try arena.dupe(u8, target.cwd) }
                else if (active.cwd.len > 0)
                    .{ .path = try arena.dupe(u8, active.cwd) }
                else
                    .inherit;
                const next_args = try coreArgs(arena, exe, args, target.id, null);
                active = pool.openSlot(own_log, .{ .spawn = .{
                    .argv = next_args,
                    .cwd = next_cwd,
                    .environ = init.environ_map,
                } }) catch {
                    active.setActive(true);
                    fallback = null;
                    continue;
                };
                rapid = false;
            },
            .core_ended => {
                if (output.len > 0) logging.writeFileOnly(.err, .tui, "core stopped: {s}", .{output});
                fallback = null;
                pool.remove(active, false);
                const session = ui.session.?;
                // A new core would not have the conversation.
                if (!saved or session.id.len == 0) {
                    return .{ .failure = try stopReason(
                        arena,
                        "the core stopped, and the session was not saved",
                        output,
                        ui.pane.editor.slice(),
                    ) };
                }
                const soon = started.untilNow(io, .awake).nanoseconds < 2 * std.time.ns_per_s;
                if (soon and rapid) {
                    return .{
                        .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                        .session_cwd = try arena.dupe(u8, session.cwd),
                        .failure = try stopReason(
                            arena,
                            "the core stopped again soon after it started",
                            output,
                            ui.pane.editor.slice(),
                        ),
                    };
                }
                rapid = soon;
                // The new core goes on with the session, directory and selection
                // of the one that ended. A session that cd'd keeps its journal
                // under the directory it started in; resuming there restores its
                // latest cwd from the journal.
                const filed_cwd = savedSessionCwd(arena, io, init.environ_map, session.cwd, session.id);
                const respawn_cwd = filed_cwd orelse session.cwd;
                core_cwd = if (respawn_cwd.len > 0) .{ .path = try arena.dupe(u8, respawn_cwd) } else .inherit;
                const resume_id = if (filed_cwd != null) session.id else "";
                core_args = try coreArgs(arena, exe, args, resume_id, .{
                    .model = try arena.dupe(u8, session.model),
                    .level = session.level,
                });
                active = try pool.openSlot(own_log, .{ .spawn = .{
                    .argv = core_args,
                    .cwd = core_cwd,
                    .environ = init.environ_map,
                } });
            },
            .core_failed => {
                if (output.len > 0) logging.writeFileOnly(.err, .tui, "core failed: {s}", .{output});
                pool.remove(active, false);
                if (fallback) |prev| if (!prev.isEnded()) {
                    fallback = null;
                    prev.setActive(true);
                    active = prev;
                    continue;
                };
                return .{
                    .session_id = try sessionId(arena, io, init.environ_map, ui.session, saved),
                    .session_cwd = try sessionCwd(arena, ui.session),
                    .failure = try stopReason(arena, "the core did not start", output, ui.pane.editor.slice()),
                };
            },
        }
    }
}

/// A file in a private directory of this process, or null when there is no
/// place for one. A `fresh` directory is empty.
fn logPath(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    fresh: bool,
) ?[]const u8 {
    const parent = runtime.runtimeParent(arena, io, env) catch return null;
    const pid = std.c.getpid();
    const root = arena.print("{s}/ui-{d}", .{ parent, pid }) catch return null;
    runtime.ensurePrivateParent(io, parent) catch return null;
    if (fresh) {
        runtime.removeStale(gpa, io, parent);
    }
    const cwd = std.Io.Dir.cwd();
    if (fresh) {
        cwd.deleteTree(io, root) catch return null;
    }
    cwd.createDir(io, root, .fromMode(0o700)) catch |err| {
        if (fresh or err != error.PathAlreadyExists) {
            return null;
        }
        runtime.verifyPrivateDir(io, root) catch return null;
    };
    runtime.writePid(io, root, pid) catch return null;
    return std.Io.Dir.path.join(arena, &.{ root, "core.log" }) catch null;
}

/// The arguments of `jig attach ADDRESS`.
pub const Attach = struct {
    address: Address,
    /// The arguments without `attach ADDRESS`, which are those of `jig`.
    args: []const []const u8,

    pub const Address = union(enum) {
        /// An open connection that this process got from the one before.
        fd: std.Io.File.Handle,
        /// The absolute path of a core's socket.
        unix: []const u8,
        /// A session identifier resolved against live cores or saved sessions.
        session: []const u8,
    };

    /// How long a UI waits for a core that restarts to listen again.
    const listen_timeout_ms = 5000;

    /// Connects to the core and configures FD_CLOEXEC and no-SIGPIPE on the
    /// resulting descriptor. Waits for a socket that a restarting core makes again.
    fn connect(self: Attach, io: std.Io) !std.Io.File {
        const file: std.Io.File = switch (self.address) {
            .fd => |fd| .{ .handle = fd, .flags = .{ .nonblocking = false } },
            .unix => |path| blk: {
                const address = try runtime.unixAddress(path);
                const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(listen_timeout_ms));
                while (true) {
                    const stream = address.connect(io) catch |err| switch (err) {
                        error.FileNotFound, error.ConnectionRefused => {
                            if (std.Io.Clock.awake.now(io).compare(.gt, deadline)) return err;
                            try std.Io.sleep(io, .fromMilliseconds(20), .awake);
                            continue;
                        },
                        else => return err,
                    };
                    break :blk .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } };
                }
            },
            .session => return error.UnknownAddress,
        };
        if (std.c.fcntl(file.handle, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) {
            if (self.address == .unix) file.close(io);
            return error.BadFileDescriptor;
        }
        noSigpipe(file.handle);
        return file;
    }
};

/// A connection to the live core that has the session `session`, when
/// there is one.
fn liveCore(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    session: Flags.Session,
) std.mem.Allocator.Error!?Adopted {
    if (session != .id) return null;
    const parent = runtime.runtimeParent(arena, io, env) catch return null;
    const path = try runtime.liveSocket(arena, io, parent, session.id) orelse return null;
    const connection = connectUnixSocket(io, path) orelse return null;
    return .{ .connection = connection, .socket = path };
}

/// The core that a UI connected to before it started.
const Adopted = struct {
    connection: std.Io.File,
    /// The path of the core's socket, when the UI connected to it.
    socket: ?[]const u8,
};

fn attachArgs(gpa: std.mem.Allocator, args: []const []const u8) !Attach {
    if (args.len < 3) return error.MissingAddress;
    const address = args[2];
    const rest = try gpa.alloc([]const u8, args.len - 2);
    errdefer gpa.free(rest);
    rest[0] = args[0];
    @memcpy(rest[1..], args[3..]);
    const unix = "unix://";
    if (std.mem.startsWith(u8, address, unix)) {
        const path = address[unix.len..];
        if (!std.Io.Dir.path.isAbsolute(path)) return error.UnknownAddress;
        return .{ .address = .{ .unix = path }, .args = rest };
    }
    const scheme = "fd://";
    if (std.mem.startsWith(u8, address, scheme)) {
        const body = address[scheme.len..];
        const fd = std.fmt.parseInt(u31, body, 10) catch return error.UnknownAddress;
        // The standard streams are the terminal.
        if (fd < 3) return error.UnknownAddress;
        return .{ .address = .{ .fd = fd }, .args = rest };
    }
    if (address.len == 0 or address[0] == '-' or std.mem.findScalar(u8, address, ':') != null) {
        return error.UnknownAddress;
    }
    if (!session_dirs.validSessionId(address)) return error.UnknownAddress;
    return .{ .address = .{ .session = address }, .args = rest };
}

const Ending = struct {
    session_id: []const u8 = "",
    session_cwd: []const u8 = "",
    failure: ?[]const u8 = null,
};

/// The id of the session to continue. Empty when it was not saved.
fn sessionId(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    session: ?protocol.Session,
    saved: bool,
) std.mem.Allocator.Error![]const u8 {
    if (!saved) return "";
    const active = session orelse return "";
    if (savedSessionCwd(arena, io, env, active.cwd, active.id) == null) return "";
    return arena.dupe(u8, active.id);
}

fn savedSessionCwd(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    id: []const u8,
) ?[]const u8 {
    if (id.len != Journal.id_len) return null;
    const root = session_dirs.root(arena, env) catch return null;
    var name_buf: [Journal.id_len + Journal.extension.len]u8 = undefined;
    const name = std.mem.print(&name_buf, "{s}" ++ Journal.extension, .{id}) catch return null;
    if (cwd.len > 0) {
        if (session_dirs.openDirExisting(io, root, cwd)) |dir| {
            defer dir.close(io);
            if (dir.statFile(io, name, .{})) |_| return cwd else |_| {}
            var compressed_buf: [Journal.id_len + Journal.compressed_extension.len]u8 = undefined;
            const compressed = std.mem.print(&compressed_buf, "{s}.gz", .{name}) catch return null;
            if (dir.statFile(io, compressed, .{})) |_| return cwd else |_| {}
        } else |_| {}
    }
    return session_dirs.findSessionCwd(arena, io, root, id) catch null;
}

fn sessionCwd(arena: std.mem.Allocator, session: ?protocol.Session) std.mem.Allocator.Error![]const u8 {
    const active = session orelse return "";
    return arena.dupe(u8, active.cwd);
}

fn terminalMode(io: std.Io, file: std.Io.File, env: *const std.process.Environ.Map) std.Io.Terminal.Mode {
    const no_color = if (env.get("NO_COLOR")) |v| v.len > 0 else false;
    const force = if (env.get("CLICOLOR_FORCE")) |v| v.len > 0 and !std.mem.eql(u8, v, "0") else false;
    return std.Io.Terminal.Mode.detect(io, file, no_color, force) catch .no_color;
}

fn writeResumeHint(term: std.Io.Terminal, session_id: []const u8) std.Io.Terminal.SetColorError!void {
    if (session_id.len == 0) return;
    try term.setColor(.dim);
    try term.writer.writeAll("Resume this session with:");
    try term.setColor(.reset);
    try term.writer.print("\njig attach {s}\n", .{session_id});
}

const keep_slots_env = "JIG_KEEP_SLOTS";

const KeptSlot = struct {
    fd: std.posix.fd_t,
    pid: u32,
    id: []const u8 = "",
    cwd: []const u8 = "",
    socket: ?[]const u8 = null,
};

fn encodeKeptSlots(arena: std.mem.Allocator, slots: []const KeptSlot) std.mem.Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, slots, .{});
}

fn decodeKeptSlots(arena: std.mem.Allocator, raw: []const u8) []const KeptSlot {
    if (raw.len == 0) return &.{};
    const parsed = std.json.parseFromSliceLeaky([]const KeptSlot, arena, raw, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};
    return parsed;
}

fn takeKeptSlots(arena: std.mem.Allocator, environ: *std.process.Environ.Map) []const KeptSlot {
    const raw = environ.get(keep_slots_env) orelse return &.{};
    const copy = arena.dupe(u8, raw) catch return &.{};
    _ = environ.swapRemove(keep_slots_env);
    return decodeKeptSlots(arena, copy);
}

/// Runs `argv` in place of this process, keeping every file in `inherit_files`
/// open across exec. Returns why it cannot.
fn replaceUi(
    io: std.Io,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    inherit_files: []const std.Io.File,
) anyerror {
    // On Linux std.process.replace ignores `inherit_files`; use std alone
    // once it keeps them open.
    var cleared: usize = 0;
    defer for (inherit_files[0..cleared]) |file| {
        _ = std.c.fcntl(file.handle, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    };
    for (inherit_files) |file| {
        if (std.c.fcntl(file.handle, std.c.F.SETFD, @as(c_int, 0)) != 0) return error.Unexpected;
        cleared += 1;
    }
    return std.process.replace(io, .{
        .argv = argv,
        .environ_map = environ,
        .inherit_files = inherit_files,
    });
}

/// Exit reason for jig, carrying the core's final output and any unsent prompt.
fn stopReason(arena: std.mem.Allocator, what: []const u8, output: []const u8, draft: []const u8) ![]const u8 {
    const shown = std.mem.trim(u8, output, &std.ascii.whitespace);
    return arena.print("{s}{s}{s}{s}{s}", .{
        what,
        if (shown.len == 0) "" else ": ",
        shown,
        if (draft.len == 0) "" else "\nthe prompt that was not sent:\n",
        draft,
    });
}

const content = @import("protocol/content.zig");
const tui_chrome = @import("tui/chrome.zig");
const tui_options = @import("tui/options.zig");
const tui_row = @import("tui/view/row.zig");
const Ui = @import("tools/registry.zig").Ui;

test "the default TUI options round-trip through ui_attach and expand to the default chrome" {
    var t: extension.TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const options = try tuiOptions(&t, try attachTui(&t));
    var acting = sample_status;
    acting.activity = .{ .text = "Working", .progress = 45 };
    const statuses = [_]ui_status.Status{
        sample_status,
        acting,
        .{ .model = "m", .cwd = "/" },
        .{
            .model = "m",
            .cwd = "/",
            .usage = .{ .output = 3 },
            .cost = .{ .unpriced = 1 },
            .context = .{ .tokens = 750, .window = 1000 },
        },
        .{ .model = "m", .cwd = "/home/u/src", .home = "/home/u/" },
    };
    for (statuses) |status| {
        try testing.expectEqual(tui_options.default_footer.len, options.footer.?.len);
        for (tui_options.default_footer, options.footer.?) |row, made| {
            try expectSameRow(
                arena,
                try tui_chrome.expandRow(arena, row, status),
                try tui_chrome.expandRow(arena, made, status),
            );
        }
        try expectSameRow(
            arena,
            try tui_chrome.expandRow(arena, tui_options.default_editor.top, status),
            try tui_chrome.expandRow(arena, options.editor.?.top, status),
        );
        try expectSameRow(
            arena,
            try tui_chrome.expandRow(arena, tui_options.default_editor.bottom, status),
            try tui_chrome.expandRow(arena, options.editor.?.bottom, status),
        );
    }
}

test "examples/tui set the footer with cache hit rate and add run time to the editor border" {
    var t: extension.TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    // The tests run in the root of the repository.
    try t.host.setModuleDirs(&.{"examples"});
    try t.loadClean("require(\"tui.footer\") require(\"tui.editor\")");
    const arena = t.dir.arena();
    const ui = try attachTui(&t);

    const options = try tuiOptions(&t, ui);
    const cached = options.footer.?;
    try testing.expectEqual(@as(usize, 2), cached.len);
    const top_row = try tui_chrome.expandRow(arena, cached[0], sample_status);
    try testing.expectEqualStrings("/work", try tui_row.plain(arena, top_row[0]));
    const bottom = try tui_chrome.expandRow(arena, cached[1], sample_status);
    try testing.expectEqual(@as(usize, 3), bottom.len);
    try testing.expectEqualStrings("↑12k ↓1.2k R8.3k $0.012 95.4%/1M", try tui_row.plain(arena, bottom[0]));
    try testing.expectEqual(content.Role.err, bottom[0][bottom[0].len - 1].style.role);
    try testing.expectEqualStrings("cache 40%", bottom[1][0].text);
    try testing.expectEqual(content.Role.muted, bottom[1][0].style.role);
    try testing.expectEqualStrings("fake/model • high", try tui_row.plain(arena, bottom[2]));
    const empty_status: ui_status.Status = .{ .model = "m", .cwd = "/" };
    const uncached_bottom = try tui_chrome.expandRow(arena, cached[1], empty_status);
    try testing.expectEqualStrings("", try tui_row.plain(arena, uncached_bottom[1]));

    const editor = options.editor.?;
    var running = sample_status;
    running.activity = .{ .text = "Working" };
    running.now_ms = 1_083_500;
    running.run_started_ms = 1_000_000;
    const expanded_top = try tui_chrome.expandRow(arena, editor.top, running);
    try testing.expectEqualStrings("  Working 1m 23s ", try tui_row.plain(arena, expanded_top[0]));
    try testing.expect(expanded_top[0][1].spinner_ms != null);
    const idle = try tui_chrome.expandRow(arena, editor.top, sample_status);
    try expectSameRow(
        arena,
        try tui_chrome.expandRow(arena, tui_options.default_editor.top, sample_status),
        idle,
    );
}

test "ui_attach hooks can assign a required theme module or tweak single theme slots" {
    var t: extension.TestHost = undefined;
    try t.init(.{});
    defer t.deinit();

    _ = try t.dir.write("themes/sample.lua",
        \\return {
        \\  roles = {
        \\    normal = { fg = "#d8dee9", bg = "#2e3440" },
        \\    accent = "#88c0d0",
        \\    error = "#bf616a",
        \\  },
        \\  syntax = {
        \\    keyword = { fg = "#81a1c1", bold = true },
        \\  },
        \\  ui = {
        \\    editor_border = "#5e81ac",
        \\    selection = { bg = "#434c5e" },
        \\  },
        \\}
    );
    try t.host.setModuleDirs(&.{t.dir.root});
    try t.loadClean(
        \\jig.on("ui_attach", function(_, event)
        \\  if event.name ~= "tui" then return end
        \\  event.options.theme = require("themes.sample")
        \\end)
    );
    const loaded = try tuiOptions(&t, try attachTui(&t));
    const look: tui_options.Look = .of(loaded);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x2e, 0x34, 0x40 } }, look.theme.role(.normal).bg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, look.theme.heading.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x5e, 0x81, 0xac } }, look.theme.editor_border.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x43, 0x4c, 0x5e } }, look.theme.selection.bg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x81, 0xa1, 0xc1 } }, look.theme.syntaxStyle(.keyword).fg);

    var partial: extension.TestHost = undefined;
    try partial.init(.{});
    defer partial.deinit();
    try partial.loadClean(
        \\jig.on("ui_attach", function(_, event)
        \\  if event.name ~= "tui" then return end
        \\  event.options.theme.roles.accent = "#88c0d0"
        \\  event.options.theme.ui.footer = 2
        \\end)
    );
    const tweaked = try tuiOptions(&partial, try attachTui(&partial));
    const tweaked_look: tui_options.Look = .of(tweaked);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, tweaked_look.theme.heading.fg);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, tweaked_look.theme.footer.fg);

    const defaults = try std.json.Stringify.valueAlloc(partial.dir.arena(), tui_options.Options{}, .{});
    const valid = try ui_options.unknown(
        partial.dir.arena(),
        defaults,
        "{\"theme\":{\"roles\":{\"accent\":\"#88c0d0\"},\"ui\":{\"editor_border\":\"#5e81ac\"}}}",
        &.{"modes"},
    );
    try testing.expectEqual(@as(usize, 0), valid.len);
    const typos = try ui_options.unknown(
        partial.dir.arena(),
        defaults,
        "{\"theme\":{\"ui\":{\"editor_bordr\":\"#5e81ac\"}}}",
        &.{"modes"},
    );
    try testing.expectEqual(@as(usize, 1), typos.len);
    try testing.expectEqualStrings("theme.ui.editor_bordr", typos[0]);
}

const sample_status: ui_status.Status = .{
    .model = "fake/model",
    .level = .high,
    .cwd = "/work",
    .usage = .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    .cost = .{ .usd = 0.0123 },
    .context = .{ .tokens = 1_000_000, .window = 1_048_576 },
};

/// Runs the ui_attach hooks for the TUI with its default options.
fn attachTui(t: *extension.TestHost) !Ui {
    const arena = t.dir.arena();
    const options_json = try std.json.Stringify.valueAlloc(arena, tui_options.Options{}, .{});
    const attaching: Ui = .{ .name = tui_options.name, .options_json = options_json };
    return t.builder.registry().uiAttach(arena, attaching, null);
}

/// The TUI options of `ui`.
fn tuiOptions(t: *extension.TestHost, ui: Ui) !tui_options.Options {
    var problem: []const u8 = "";
    return tui_options.read(t.dir.arena(), ui.options_json, &problem);
}

/// Expects the segments of `row` to have the spans of `expected`, without
/// the spans that have no text.
fn expectSameRow(arena: std.mem.Allocator, expected: tui_chrome.Row, row: tui_chrome.Row) !void {
    try testing.expectEqual(expected.len, row.len);
    for (expected, row) |want, got| {
        try testing.expectEqualDeep(try spansWithText(arena, want), try spansWithText(arena, got));
    }
}

fn spansWithText(arena: std.mem.Allocator, segment: tui_row.Segment) ![]const tui_row.Span {
    var spans: std.ArrayList(tui_row.Span) = .empty;
    for (segment) |span| if (span.text.len > 0) try spans.append(arena, span);
    return spans.items;
}

test "why jig stops names what the core wrote and keeps the prompt that was not sent" {
    const arena = testing.allocator;
    const plain = try stopReason(arena, "the core did not start", " \n", "");
    defer arena.free(plain);
    try testing.expectEqualStrings("the core did not start", plain);
    const full = try stopReason(arena, "the core stopped, and the session was not saved", "boom\n", "one\n\ntwo");
    defer arena.free(full);
    try testing.expectEqualStrings(
        "the core stopped, and the session was not saved: boom\nthe prompt that was not sent:\none\n\ntwo",
        full,
    );
}

test "writeResumeHint prints the resume command only when a session id is present" {
    var empty: std.Io.Writer.Allocating = .init(testing.allocator);
    defer empty.deinit();
    try writeResumeHint(.{ .writer = &empty.writer, .mode = .escape_codes }, "");
    try testing.expectEqualStrings("", empty.written());

    var plain: std.Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try writeResumeHint(.{ .writer = &plain.writer, .mode = .no_color }, "20261124T140607-e3b1d764");
    try testing.expectEqualStrings(
        "Resume this session with:\njig attach 20261124T140607-e3b1d764\n",
        plain.written(),
    );

    var styled: std.Io.Writer.Allocating = .init(testing.allocator);
    defer styled.deinit();
    try writeResumeHint(.{ .writer = &styled.writer, .mode = .escape_codes }, "20261124T140607-e3b1d764");
    try testing.expectEqualStrings(
        "\x1b[2mResume this session with:\x1b[0m\njig attach 20261124T140607-e3b1d764\n",
        styled.written(),
    );
}

test "sessionId returns empty until the session file exists on disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
    const state = try std.Io.Dir.path.join(arena, &.{ base, "state" });

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state);

    const id = "20261124T140607-e3b1d764";
    const session: protocol.Session = .{ .id = id, .model = "", .cwd = work };
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, true));
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, false));

    const root = try session_dirs.root(arena, &env);
    const dir = try session_dirs.openDir(io, root, work);
    defer dir.close(io);
    var journal: Journal = undefined;
    try journal.createDeferred(testing.allocator, io, dir, id, work);
    defer journal.close();

    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, true));
    _ = try journal.user(.{ .text = "hello" }, 0);
    try testing.expectEqualStrings(id, try sessionId(arena, io, &env, session, true));
    try testing.expectEqualStrings("", try sessionId(arena, io, &env, session, false));

    const moved: protocol.Session = .{ .id = id, .model = "", .cwd = other };
    try testing.expectEqualStrings(id, try sessionId(arena, io, &env, moved, true));
    try testing.expectEqualStrings(work, savedSessionCwd(arena, io, &env, other, id).?);
}

test "session_list merges saved sessions, live unrecorded cores, and older-core locks" {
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

    const sessions_root = try std.Io.Dir.path.join(arena, &.{ temp.path(), "sessions" });
    const work = try std.Io.Dir.path.join(arena, &.{ temp.path(), "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ temp.path(), "other" });
    const runtime_parent = try std.Io.Dir.path.join(arena, &.{ temp.path(), "runtime" });

    // Create two saved sessions in `work`: one unlocked, one locked by an older core (no socket).
    const work_dir = try session_dirs.openDir(io, sessions_root, work);
    defer work_dir.close(io);

    const idle_id = "20260101T000001-00000001";
    var j1: Journal = undefined;
    try j1.create(io, work_dir, idle_id, work);
    _ = try j1.user(.{ .text = "saved prompt" }, 1000);
    j1.close();

    const old_id = "20260101T000002-00000002";
    var j2: Journal = undefined;
    try j2.create(io, work_dir, old_id, work);
    _ = try j2.user(.{ .text = "older core prompt" }, 2000);
    defer j2.close();

    // Start a real live unrecorded core on a runtime socket under `runtime_parent`.
    const live_id = "20260101T000003-00000003";
    const live_dir = try std.Io.Dir.path.join(arena, &.{ runtime_parent, live_id });
    try std.Io.Dir.cwd().createDirPath(io, live_dir);
    try runtime.writePid(io, live_dir, std.c.getpid());
    const sock_path = try std.Io.Dir.path.join(arena, &.{ live_dir, runtime.socket_name });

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
    var sock = try runtime.Socket.listen(testing.allocator, io, live_dir, null, socket_ui.ui());
    defer sock.destroy();

    // Include one known live session in `other` to verify cwd filtering.
    const known = [_]session_list.Known{.{
        .id = "20260101T000004-00000004",
        .cwd = other,
        .preview = "other project",
        .state = .running,
    }};

    const cwd_entries = try session_list.list(testing.allocator, io, sessions_root, runtime_parent, work, &known);
    defer session_list.freeEntries(testing.allocator, cwd_entries);
    try testing.expectEqual(@as(usize, 3), cwd_entries.len);
    // Live session sorted first.
    try testing.expectEqualStrings(live_id, cwd_entries[0].id);
    try testing.expectEqual(session_list.LiveState.idle, cwd_entries[0].live.?);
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
    const all_entries = try session_list.list(testing.allocator, io, sessions_root, runtime_parent, null, &known);
    defer session_list.freeEntries(testing.allocator, all_entries);
    try testing.expectEqual(@as(usize, 4), all_entries.len);
}

test {
    _ = @import("base/Latch.zig");
    _ = @import("base/paths.zig");
    _ = @import("base/pending.zig");
    _ = @import("runtime/peer.zig");
    _ = @import("runtime/runtime.zig");
    _ = @import("base/log.zig");
    _ = @import("lua/library.zig");
    _ = @import("tui/spinner.zig");
    _ = @import("protocol/status.zig");
    _ = @import("tui/keys.zig");
    _ = @import("tui/layout.zig");
    _ = @import("protocol/actions.zig");
    _ = @import("core/Vars.zig");
    _ = @import("protocol/dialog.zig");
    _ = @import("protocol/options.zig");
    _ = @import("core/core.zig");
    _ = @import("core/Outbox.zig");
    _ = @import("core/Loop.zig");
    _ = @import("core/Agent.zig");
    _ = @import("core/Run.zig");
    _ = @import("child.zig");
    _ = @import("sandbox/denials.zig");
    _ = @import("core/compaction.zig");
    _ = @import("providers/config.zig");
    _ = @import("providers/auth.zig");
    _ = @import("providers/catalog.zig");
    _ = @import("protocol/content.zig");
    _ = @import("tui/editor.zig");
    _ = @import("tui/clipboard.zig");
    _ = @import("lua/extension.zig");
    _ = @import("lua/lua.zig");
    _ = @import("lua/LuaActor.zig");
    _ = @import("models.zig");
    _ = @import("protocol/protocol.zig");
    _ = @import("providers/provider.zig");
    _ = @import("tools/registry.zig");
    _ = @import("tools/mcp.zig");
    _ = @import("net/oauth.zig");
    _ = @import("net/http.zig");
    _ = @import("net/tls.zig");
    _ = @import("remote.zig");
    _ = @import("sandbox/sandbox.zig");
    _ = @import("session/Journal.zig");
    _ = @import("session/dirs.zig");
    _ = @import("session/list.zig");
    _ = @import("web/web.zig");
    _ = @import("web/Bridge.zig");
    _ = @import("web/protocol_ts.zig");
    _ = @import("providers/http.zig");
    _ = @import("providers/fake.zig");
    _ = @import("testing.zig");
    _ = @import("tools/tools.zig");
    _ = @import("tui/images.zig");
    _ = @import("tui/view/picture.zig");
    _ = @import("tui/transcript.zig");
    _ = @import("tui/local_time.zig");
    _ = @import("base/trace.zig");
    _ = @import("tui/markdown.zig");
    _ = @import("tui/source.zig");
    _ = @import("tui/syntax.zig");
    _ = @import("tui/options.zig");
    _ = @import("prompt/prompt.zig");
    _ = @import("prompt/docs.zig");
    _ = @import("sandbox/shims.zig");
    _ = @import("prompt/context.zig");
    _ = @import("prompt/FileCache.zig");
    _ = @import("prompt/skills.zig");
    _ = @import("prompt/resources.zig");
    _ = @import("prompt/agents.zig");
    _ = @import("tui/view/markdown.zig");
    _ = @import("tui/tui.zig");
    _ = @import("tui/chrome.zig");
    _ = @import("tui/view/row.zig");
    _ = @import("tui/view/dialog.zig");
    _ = @import("tui/view/root.zig");
    _ = @import("tui/view/testing.zig");
    _ = @import("tui/view/text.zig");
    _ = @import("tui/view/gutter.zig");
    _ = @import("tui/view/selection.zig");
    _ = @import("tui/view/body.zig");
    _ = @import("tui/view/tool.zig");
    _ = @import("tui/view/transcript.zig");
    _ = @import("tui/view/Memo.zig");
    _ = @import("session/Store.zig");
    _ = @import("protocol/wire.zig");
}

const testing = std.testing;
const tools = @import("tools/tools.zig");
const Watchdog = @import("testing.zig").Watchdog;
const Fixture = @import("tui/view/testing.zig").Fixture;

test "a model flag without a name is reported" {
    try testing.expectError(error.MissingModel, parseFlags(&.{ "jig", "--model" }));
}

test "the thinking flag sets the level" {
    try testing.expectEqual(null, (try parseFlags(&.{ "jig", "--model", "fake" })).level);
    try testing.expectEqual(
        models.Level.max,
        (try parseFlags(&.{ "jig", "--thinking", "max", "--model", "fake" })).level.?,
    );
    try testing.expectEqual(
        models.Level.off,
        (try parseFlags(&.{ "jig", "--model", "fake", "--thinking", "off" })).level.?,
    );
}

test "a thinking flag without a level or with an unknown level is reported" {
    try testing.expectError(error.MissingLevel, parseFlags(&.{ "jig", "--model", "fake", "--thinking" }));
    try testing.expectError(error.UnknownLevel, parseFlags(&.{ "jig", "--model", "fake", "--thinking", "extreme" }));
}

test "the stdio flag gives jig serve a client, anywhere among the flags" {
    var unknown: []const u8 = "";
    try testing.expect(!(try parseFlagsNaming(&.{ "jig", "--model", "fake" }, .serve, &unknown)).stdio);
    try testing.expect((try parseFlagsNaming(&.{ "jig", "--stdio", "--model", "fake" }, .serve, &unknown)).stdio);
    try testing.expect((try parseFlagsNaming(&.{ "jig", "--model", "fake", "--stdio" }, .serve, &unknown)).stdio);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--stdio" }, .ui, &unknown));
    try testing.expectEqualStrings("--stdio", unknown);
}

test "the session flags pick a new session, none, the one used last or one by its id" {
    try testing.expectEqual(Flags.Session.new, (try parseFlags(&.{"jig"})).session);
    try testing.expectEqual(Flags.Session.none, (try parseFlags(&.{ "jig", "--no-session" })).session);
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "--continue" })).session);
    var unknown: []const u8 = "";
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--session", "abc" }, .ui, &unknown));
    try testing.expectEqualStrings("--session", unknown);
    const serve_flags = try parseFlagsNaming(&.{ "jig", "--session", "abc" }, .serve, &unknown);
    try testing.expectEqualStrings("abc", serve_flags.session.id);
    try testing.expectError(error.MissingSession, parseFlagsNaming(&.{ "jig", "--session" }, .serve, &unknown));
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).model);
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).level);
}

test "--log-file names the file of the standard error" {
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).log_file);
    try testing.expectEqualStrings("core.log", (try parseFlags(&.{ "jig", "--log-file", "core.log" })).log_file.?);
    try testing.expectError(error.MissingLogFile, parseFlags(&.{ "jig", "--log-file" }));
}

test "--no-init skips init.lua" {
    try testing.expect(!(try parseFlags(&.{"jig"})).no_init);
    try testing.expect((try parseFlags(&.{ "jig", "--no-init" })).no_init);
}

test "-c is a short form of --continue" {
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "-c" })).session);
}

test "jig attach takes the address of a core and the flags of jig" {
    const attach = try attachArgs(testing.allocator, &.{ "jig", "attach", "fd://3", "--no-init" });
    defer testing.allocator.free(attach.args);
    try testing.expectEqual(3, attach.address.fd);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--no-init" }), attach.args);
    const socket = try attachArgs(testing.allocator, &.{ "jig", "attach", "unix:///tmp/sock" });
    defer testing.allocator.free(socket.args);
    try testing.expectEqualStrings("/tmp/sock", socket.address.unix);
    const session = try attachArgs(testing.allocator, &.{ "jig", "attach", "20261124T140607-e3b1d764", "--no-init" });
    defer testing.allocator.free(session.args);
    try testing.expectEqualStrings("20261124T140607-e3b1d764", session.address.session);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--no-init" }), session.args);
    try testing.expectError(error.MissingAddress, attachArgs(testing.allocator, &.{ "jig", "attach" }));
    for ([_][]const u8{
        "fd://",
        "fd://x",
        "fd://-1",
        "fd://2",
        "fd://3?",
        "fd://3?pid=",
        "fd://3?pid=77",
        "fd://3?pid=x",
        "fd://3?uid=7",
        "/tmp/sock",
        "unix://",
        "unix://sock",
        "localhost:7000",
        "tcp://localhost:7000",
        "../bad",
        "-flag",
    }) |address| {
        try testing.expectError(error.UnknownAddress, attachArgs(testing.allocator, &.{ "jig", "attach", address }));
    }
}

test "an argument that jig does not know is an error that names it" {
    var unknown: []const u8 = "";
    try testing.expectError(
        error.UnknownArgument,
        parseFlagsNaming(&.{ "jig", "--model", "fake", "-x", "--continue" }, .ui, &unknown),
    );
    try testing.expectEqualStrings("-x", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--contineu" }, .ui, &unknown));
    try testing.expectEqualStrings("--contineu", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "prompt" }, .ui, &unknown));
    try testing.expectEqualStrings("prompt", unknown);
    // The value of a flag is not a separate argument.
    try testing.expectEqualStrings("-x", (try parseFlags(&.{ "jig", "--model", "-x" })).model.?);
}

test "a restart that cannot start the program lets the core's end read on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: std.Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    var end: remote.CoreEnd = .{ .gpa = testing.allocator, .io = testing.io, .out = &out.writer, .log = &log.writer };
    var replacer: Replacer = .{
        .io = testing.io,
        .arena = arena_state.allocator(),
        .exe = "/nonexistent/jig",
        .args = &.{"jig"},
        .end = &end,
    };

    try testing.expectEqual(error.FileNotFound, Replacer.run(&replacer, "", null, .low));
    try testing.expect(end.settled.isSet());
}

test "kept preserves value tokens of --log-file even when they look like dropped flags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = try kept(arena, &.{"jig"}, &.{ "jig", "--log-file", "--stdio", "-c", "--model", "m" }, true, true);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--log-file", "--stdio" }), got.items);
}

test "logPath wipes the process directory when fresh and keeps it when reused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const root = tmp.path();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("TMPDIR", root);
    try env.put("XDG_RUNTIME_DIR", root);

    const first = logPath(testing.allocator, arena, testing.io, &env, true).?;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = first, .data = "old" });
    const reused = logPath(testing.allocator, arena, testing.io, &env, false).?;
    try testing.expectEqualStrings(first, reused);
    const kept_data = try std.Io.Dir.cwd().readFileAlloc(testing.io, reused, arena, .limited(64));
    try testing.expectEqualStrings("old", kept_data);

    const reset = logPath(testing.allocator, arena, testing.io, &env, true).?;
    try testing.expectEqualStrings(first, reset);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, reset, .{}));
}

test "initial core gets UI flags while restarted core resumes session and selection" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = [_][]const u8{
        "jig",
        "--model",
        "fake",
        "--continue",
        "--thinking",
        "high",
        "--session",
        "old",
        "--no-session",
    };

    const first = try coreArgs(arena, "/bin/jig", &args, "", null);
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --model fake --continue --thinking high --session old --no-session",
        try std.mem.join(arena, " ", first),
    );

    // A core makes the arguments of the core after it from its own.
    const from_core = try coreArgs(
        arena,
        "/bin/jig",
        &.{ "/bin/jig", "--stdio", "--session", "old", "--model", "fake" },
        "new",
        .{ .model = "kimi", .level = .low },
    );
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --session new --model kimi --thinking low",
        try std.mem.join(arena, " ", from_core),
    );

    // A model that does not reason has no level to pass on.
    const next = try coreArgs(arena, "/bin/jig", &args, "new", .{ .model = "plain", .level = null });
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session --session new --model plain",
        try std.mem.join(arena, " ", next),
    );

    // Without a session file, the selection is all that the next core gets.
    const no_session = try coreArgs(
        arena,
        "/bin/jig",
        &.{ "jig", "--no-session", "--model", "fake", "-c" },
        "",
        .{ .model = "kimi", .level = .max },
    );
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session -c --model kimi --thinking max",
        try std.mem.join(arena, " ", no_session),
    );

    // A UI that starts again goes on in the same way, as a UI.
    // Without a model that can be used, there is none to pass on.
    const none = try coreArgs(arena, "/bin/jig", &args, "new", .{ .model = "", .level = null });
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session --session new",
        try std.mem.join(arena, " ", none),
    );

    // A UI that starts again gets the session and the selection from its core.
    const ui = try uiArgs(arena, "/bin/jig", .{ .fd = 5 }, &args);
    try testing.expectEqualStrings("/bin/jig attach fd://5 --no-session", try std.mem.join(arena, " ", ui));
    const socket = try uiArgs(arena, "/bin/jig", .{ .unix = "/run/sock" }, &args);
    try testing.expectEqualStrings(
        "/bin/jig attach unix:///run/sock --no-session",
        try std.mem.join(arena, " ", socket),
    );
}

test "kept background slots round-trip through JIG_KEEP_SLOTS and are stripped from env" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = [_]KeptSlot{
        .{ .fd = 7, .pid = 1234, .id = "20261202T180000-01234567", .cwd = "/tmp/my project:1" },
        .{
            .fd = 9,
            .pid = 0,
            .id = "20261202T180001-89abcdef",
            .cwd = "/tmp/other",
            .socket = "/tmp/run/sock",
        },
    };
    const encoded = try encodeKeptSlots(arena, &original);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(keep_slots_env, encoded);

    const taken = takeKeptSlots(arena, &env);
    try testing.expectEqual(@as(?[]const u8, null), env.get(keep_slots_env));
    try testing.expectEqual(original.len, taken.len);
    for (original, taken) |want, got| {
        try testing.expectEqual(want.fd, got.fd);
        try testing.expectEqual(want.pid, got.pid);
        try testing.expectEqualStrings(want.id, got.id);
        try testing.expectEqualStrings(want.cwd, got.cwd);
        if (want.socket) |ws| {
            try testing.expectEqualStrings(ws, got.socket.?);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), got.socket);
        }
    }

    try testing.expectEqual(@as(usize, 0), decodeKeptSlots(arena, "not json").len);
}

test "SessionPool keeps background core alive across adopt and reaps its PID" {
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = try tmp.env(arena);
    const exe = try helpers.builtJig(testing.allocator);
    defer testing.allocator.free(exe);

    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();

    var pool: SessionPool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .ui = ui,
        .sessions_root = null,
        .runtime_parent = null,
    };
    defer pool.disconnectAll();

    // Start two cores: one active, one background.
    const active_slot = try pool.openSlot(null, .{ .spawn = .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .cwd = .{ .dir = tmp.dir },
        .environ = &env,
    } });
    active_slot.setActive(false);

    const bg_slot = try pool.openSlot(null, .{ .spawn = .{
        .argv = &.{ exe, "serve", "--stdio", "--no-session", "--no-init", "--model", "fake" },
        .cwd = .{ .dir = tmp.dir },
        .environ = &env,
    } });
    bg_slot.setActive(false);
    bg_slot.id = try testing.allocator.dupe(u8, "20261202T190000-abcdef01");
    bg_slot.cwd = try testing.allocator.dupe(u8, tmp.path());
    active_slot.setActive(true);

    const bg_pid = bg_slot.child.process.id.?;
    const preserved = try pool.collectKeptSlots(arena, active_slot);
    try testing.expectEqual(@as(usize, 1), preserved.slots.len);
    try testing.expectEqual(@as(usize, 2), preserved.files.len);
    try testing.expectEqual(bg_slot.child.connection.handle, preserved.slots[0].fd);
    try testing.expectEqual(@as(u32, @intCast(bg_pid)), preserved.slots[0].pid);
    try testing.expectEqualStrings("20261202T190000-abcdef01", preserved.slots[0].id);
    try testing.expectEqualStrings(tmp.path(), preserved.slots[0].cwd);

    // Background core stays alive while kept in the pool and is findable by id.
    try testing.expectEqual(bg_slot, pool.findAlive("20261202T190000-abcdef01").?);
    // Clean removal stops and reaps the background core PID.
    pool.remove(bg_slot, false);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(bg_pid, @fromBackingInt(0)));
}

const Loaded = struct {
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    config: config.Config,

    fn init(self: *Loaded, variables: []const [2][]const u8, input: config.Input) !void {
        self.arena_state = .init(testing.allocator);
        self.env = .init(testing.allocator);
        for (variables) |variable| try self.env.put(variable[0], variable[1]);
        self.config = try config.build(self.arena_state.allocator(), input, &self.env);
    }

    fn deinit(self: *Loaded) void {
        self.env.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Selected model id for `name` (empty if none) and any notice explaining
    /// why `name` could not be used.
    fn start(self: *Loaded, name: []const u8) !struct { id: []const u8, notice: []const u8 } {
        const arena = self.arena_state.allocator();
        const entries = try entriesFor(arena, &self.config, name);
        const started = try startModel(arena, &self.config, entries, name);
        return .{ .id = if (started.model) |index| entries[index].id else "", .notice = started.notice orelse "" };
    }
};

test "fake model is enabled only when requested at startup without env vars" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "small", .id = "s" }} },
    } });
    defer loaded.deinit();
    try testing.expectEqualStrings("fake", (try loaded.start("fake")).id);
    try testing.expectEqual(
        null,
        models.indexOf(try entriesFor(loaded.arena_state.allocator(), &loaded.config, "small"), "fake"),
    );
}

test "unknown model warns with known names and selects first usable model" {
    var loaded: Loaded = undefined;
    try loaded.init(
        &.{},
        .{
            .providers = &.{
                .{
                    .name = "local",
                    .url = "http://localhost/v1",
                    .models = &.{ .{ .name = "a", .id = "a" }, .{ .name = "b", .id = "b" } },
                },
            },
        },
    );
    defer loaded.deinit();
    const started = try loaded.start("gpt");
    try testing.expectEqualStrings("unknown model gpt; known models: local/a, local/b", started.notice);
    try testing.expectEqualStrings("a", started.id);
}

test "missing initial model selects first usable model or none when unavailable" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "away", .url = "https://${AWAY_HOST}/v1", .models = &.{.{ .name = "a", .id = "away-a" }} },
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "b", .id = "local-b" }} },
    } });
    defer loaded.deinit();
    const started = try loaded.start("");
    try testing.expectEqualStrings("local-b", started.id);
    try testing.expectEqualStrings("", started.notice);

    loaded.config = try config.build(loaded.arena_state.allocator(), .{ .providers = &.{} }, &loaded.env);
    const none = try loaded.start("");
    try testing.expectEqualStrings("", none.id);
    try testing.expectEqualStrings("", none.notice);
}

test "ambiguous short model name lists full names while full name selects it" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "kimi", .id = "local-kimi" }} },
        .{ .name = "gateway", .url = "http://localhost/v2", .models = &.{.{ .name = "kimi", .id = "gateway-kimi" }} },
    } });
    defer loaded.deinit();
    try testing.expectEqualStrings(
        "the model kimi is in more than one provider; name one of gateway/kimi, local/kimi",
        (try loaded.start("kimi")).notice,
    );
    try testing.expectEqualStrings("local-kimi", (try loaded.start("local/kimi")).id);
    try testing.expectEqualStrings("gateway-kimi", (try loaded.start("gateway/kimi")).id);
}

test "model whose provider lacks env var or key reports why and starts without a model" {
    const hosted: []const config.ProviderEntry = &.{.{
        .name = "hosted",
        .url = "https://llm.example/${HOSTED_ACCOUNT}/v1",
        .models = &.{.{ .name = "big", .id = "hosted-big" }},
    }};
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = hosted });
    defer loaded.deinit();
    const unset = try loaded.start("hosted/big");
    try testing.expectEqualStrings(
        "the model hosted/big cannot be used: the provider hosted is not available: " ++
            "HOSTED_ACCOUNT is not set",
        unset.notice,
    );
    try testing.expectEqualStrings("", unset.id);

    const arena = loaded.arena_state.allocator();
    loaded.config = try config.build(
        arena,
        .{
            .providers = hosted,
            .credentials = &.{
                .{ .provider = "hosted", .problem = "HOSTED_API_KEY is not set", .missing = true },
            },
        },
        &loaded.env,
    );
    try testing.expectEqualStrings(
        "the model hosted/big cannot be used: the provider hosted is not available: " ++
            "HOSTED_API_KEY is not set",
        (try loaded.start("hosted/big")).notice,
    );

    try loaded.env.put("HOSTED_ACCOUNT", "1");
    loaded.config = try config.build(arena, .{ .providers = hosted }, &loaded.env);
    try testing.expectEqualStrings("hosted-big", (try loaded.start("hosted/big")).id);
}

test "pending catalog model uses placeholder by full name or unique short name" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "gw", .url = "https://gw.example/", .catalog = .{ .url = "models" } },
        .{
            .name = "other",
            .url = "https://other.example/",
            .catalog = .{ .url = "models" },
            .models = &.{.{ .name = "known", .id = "k" }},
        },
        .{ .name = "away", .url = "https://${AWAY_HOST}/", .catalog = .{ .url = "models" } },
    } });
    defer loaded.deinit();
    const waiting = [_][]const u8{ "gw", "away" };
    const late = pendingModel(&loaded.config, &waiting, "gw/org/big").?;
    try testing.expectEqualStrings("org/big", late.name);
    try testing.expectEqualStrings("org/big", late.id);
    try testing.expectEqualStrings("gw", late.provider);
    try testing.expect(late.pending);
    // The provider that cannot be used does not wait.
    try testing.expectEqualStrings("gw", pendingModel(&loaded.config, &waiting, "big").?.provider);
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "away/big"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "other/new"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "known"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &.{ "gw", "other" }, "big"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &.{"gw"}, ""));
}

test "fetched catalog updates running agent and caches copy for next start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    const body = "{\"data\":[{\"id\":\"m1\"}]}";
    var server: catalog.TestServer = undefined;
    try server.start(
        std.fmt.comptimePrint(
            "HTTP/1.1 200 OK\r\netag: \"v1\"\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ),
    );
    defer server.deinit();
    const settings: extension.Host.Settings = .{
        .providers = &.{.{ .name = "mock", .url = server.url(), .catalog = .{ .url = "models" } }},
    };
    var notices: std.ArrayList(protocol.Notice) = .empty;

    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer catalogs.deinit();
    catalogs.model = "mock/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged }, &env);
    catalogs.loaded = &loaded;
    try catalogs.addPending(arena, &loaded, "mock/m1");
    try testing.expect(loaded.models[0].pending);

    var script: helpers.Scripted = .init(&.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    catalogs.run(core);
    try testing.expect(std.mem.startsWith(u8, try server.received(), "GET /v1/models HTTP/1.1\r\n"));
    var tries: usize = 0;
    while (core.choose("", "mock/m1", null)) |_| break else |_| {
        tries += 1;
        if (tries == 500) return error.Timeout;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    var again: Catalogs = undefined;
    try again.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer again.deinit();
    try testing.expectEqualStrings("m1", again.merged[0].models[0].id);
    try testing.expectEqualStrings("\"v1\"", again.states[0].etag.?);
    try testing.expectEqual(0, notices.items.len);
}

/// A refresh of the catalog of the provider `mock` against a local server,
/// with a core that waits for `mock/late` when there is no copy.
const CatalogTest = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    server: catalog.TestServer,
    settings: extension.Host.Settings,
    notices: std.ArrayList(protocol.Notice) = .empty,
    catalogs: Catalogs,
    loaded: config.Config,
    script: helpers.Scripted,
    log: helpers.EventLog(protocol.Message),
    core: *Core,
    link: *Connection = undefined,

    const given = [_]config.Model{.{ .name = "s1", .id = "s1" }};

    /// Pre-existing cached catalog body before startup.
    fn init(self: *CatalogTest, response: []const u8, copy: ?catalog.Cached) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        const arena = self.arena_state.allocator();
        self.env = .init(testing.allocator);
        try self.env.put("XDG_CACHE_HOME", try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        if (copy) |cached| try catalog.save(arena, testing.io, try catalog.cachePath(arena, &self.env, "mock"), cached);
        try self.server.start(response);
        self.settings = .{
            .providers = try arena.dupe(
                config.ProviderEntry,
                &.{.{ .name = "mock", .url = self.server.url(), .catalog = .{ .url = "models" }, .models = &given }},
            ),
        };
        self.notices = .empty;
        try self.catalogs.init(
            testing.allocator,
            arena,
            testing.io,
            &self.env,
            null,
            &self.settings,
            &.{},
            &self.notices,
        );
        self.catalogs.model = "mock/s1";
        self.loaded = try config.build(arena, .{ .providers = self.catalogs.merged }, &self.env);
        self.catalogs.loaded = &self.loaded;
        const name = if (copy == null) "mock/late" else "mock/s1";
        try self.catalogs.addPending(arena, &self.loaded, name);
        self.script = .init(&.{});
        self.log = .{ .skip = helpers.isState };
        self.core = try Core.init(testing.allocator, testing.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = self.script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = self.loaded.models,
            .model = models.indexOf(self.loaded.models, name).?,
            .cwd = "/work",
        });
        try self.core.start();
        self.link = try self.core.connect(self.log.deliveries(), null);
        const root = try testing.allocator.dupe(u8, self.core.id);
        _ = self.link.requests().send(.{ .id = 0, .method = .{ .subscribe = root } });
        const rep = try testing.allocator.dupe(u8, self.core.id);
        _ = self.link.requests().send(.{ .id = 1, .method = .{ .replay = .{ .agent = rep } } });
        try self.log.waitFor(.replay_end, 1);
    }

    fn deinit(self: *CatalogTest) void {
        self.link.close();
        self.core.deinit();
        self.log.deinit();
        self.script.deinit();
        self.catalogs.deinit();
        self.server.deinit();
        self.env.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    /// The notices of the UI once `count` came.
    fn noticesAfterRun(self: *CatalogTest, count: usize) ![]const []const u8 {
        self.catalogs.run(self.core);
        if (count == 0) try testing.io.sleep(.fromMilliseconds(50), .awake) else try self.log.waitFor(.notice, count);
        self.log.collect();
        var texts: std.ArrayList([]const u8) = .empty;
        for (self.log.events.items) |event| if (event == .notice) try texts.append(
            self.arena_state.allocator(),
            event.notice.text,
        );
        return texts.items;
    }
};

const failing_head = "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
const listed_copy: catalog.Cached = .{ .body = "{\"data\":[{\"id\":\"m1\"}]}", .etag = "\"v1\"" };

test "failed catalog fetch clears pending wait or falls back to cached copy" {
    {
        var t: CatalogTest = undefined;
        try t.init(failing_head, null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock could not be fetched: HTTP 500; it has no models yet",
            texts[0],
        );
        try testing.expectEqualStrings("the model mock/late is not known any more; using mock/s1", texts[1]);
        try testing.expectEqualStrings("mock/s1", t.core.current("").model);
    }
    {
        var t: CatalogTest = undefined;
        try t.init(failing_head, listed_copy);
        defer t.deinit();
        const texts = try t.noticesAfterRun(1);
        try testing.expectEqual(1, texts.len);
        try testing.expectEqualStrings("the catalog of mock could not be fetched: HTTP 500; using the copy", texts[0]);
        try t.core.choose("", "mock/m1", null);
    }
}

test "a catalog whose body cannot be read, or a 304 without a copy, ends the wait for its model" {
    {
        var t: CatalogTest = undefined;
        try t.init("HTTP/1.1 200 OK\r\ncontent-length: 8\r\nconnection: close\r\n\r\nnot json", null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock cannot be read: it is not a list of models in the OpenAI form; it has no models yet",
            texts[0],
        );
    }
    {
        var t: CatalogTest = undefined;
        try t.init("HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n", null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock could not be fetched: HTTP 304 without a copy; it has no models yet",
            texts[0],
        );
        try testing.expectEqualStrings("mock/s1", t.core.current("").model);
    }
}

test "a catalog whose copy is current changes nothing" {
    var t: CatalogTest = undefined;
    try t.init("HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n", listed_copy);
    defer t.deinit();
    try testing.expectEqual(0, (try t.noticesAfterRun(0)).len);
    try testing.expect(std.mem.find(u8, try t.server.received(), "\r\nif-none-match: \"v1\"\r\n") != null);
    try testing.expectEqual(0, t.log.count(.models));
    try t.core.choose("", "mock/m1", null);
}

test "catalog refresh waits for async auth command and clears pending wait on auth failure" {
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        try env.put("PATH", "/usr/bin:/bin");

        var server: catalog.TestServer = undefined;
        const body = "{\"data\":[{\"id\":\"m1\"}]}";
        const reply = try arena.print(
            "HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        );
        try server.start(reply);
        defer server.deinit();

        const auth_sources = [_]auth.Source{.{ .provider = "mock", .command = &.{ "printf", "cmd-secret\\n" } }};
        const credentials = try auth.resolve(arena, testing.io, .{
            .sources = &auth_sources,
            .env = &env,
            .now_ms = 0,
            .defer_commands = true,
        });
        const settings: extension.Host.Settings = .{
            .providers = &.{.{ .name = "mock", .url = server.url(), .catalog = .{ .url = "models" } }},
            .auth = &auth_sources,
        };
        var notices: std.ArrayList(protocol.Notice) = .empty;
        var catalogs: Catalogs = undefined;
        try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, credentials, &notices);
        defer catalogs.deinit();
        catalogs.model = "mock/m1";
        var loaded = try config.build(arena, .{ .providers = catalogs.merged, .credentials = credentials }, &env);
        catalogs.loaded = &loaded;
        try catalogs.addPending(arena, &loaded, "mock/m1");

        var commands = try auth.Commands.init(
            testing.allocator,
            testing.io,
            &env,
            &auth_sources,
            loaded.providers,
            .fromSeconds(5),
        );
        defer commands.deinit();
        catalogs.auth_commands = &commands;

        var script: helpers.Scripted = .init(&.{});
        defer script.deinit();
        const core = try Core.init(testing.allocator, testing.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = loaded.models,
            .model = 0,
            .cwd = "/work",
        });
        defer core.deinit();
        var log: helpers.EventLog(protocol.Message) = .{ .skip = helpers.isState };
        defer log.deinit();
        try core.start();
        defer core.stop();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = try testing.allocator.dupe(u8, core.id) } });
        try log.waitFor(.response, 1);
        commands.start(authFailure(core));
        defer commands.stop();

        catalogs.run(core);
        try log.waitFor(.models, 1);
        const received = try server.received();
        try testing.expect(std.mem.find(u8, received, "\r\nauthorization: Bearer cmd-secret\r\n") != null);
        try core.choose("", "mock/m1", null);
    }

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        try env.put("PATH", "/usr/bin:/bin");

        const auth_sources = [_]auth.Source{.{
            .provider = "mock",
            .command = &.{ "/bin/sh", "-c", "echo 'bad key' >&2; exit 2" },
        }};
        const credentials = try auth.resolve(arena, testing.io, .{
            .sources = &auth_sources,
            .env = &env,
            .now_ms = 0,
            .defer_commands = true,
        });
        const given = [_]config.Model{.{ .name = "s1", .id = "s1" }};
        const settings: extension.Host.Settings = .{
            .providers = &.{.{
                .name = "mock",
                .url = "http://127.0.0.1:1/",
                .catalog = .{ .url = "models" },
                .models = &given,
            }},
            .auth = &auth_sources,
        };
        var notices: std.ArrayList(protocol.Notice) = .empty;
        var catalogs: Catalogs = undefined;
        try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, credentials, &notices);
        defer catalogs.deinit();
        catalogs.model = "mock/s1";
        var loaded = try config.build(arena, .{ .providers = catalogs.merged, .credentials = credentials }, &env);
        catalogs.loaded = &loaded;
        try catalogs.addPending(arena, &loaded, "mock/m1");

        var commands = try auth.Commands.init(
            testing.allocator,
            testing.io,
            &env,
            &auth_sources,
            loaded.providers,
            .fromSeconds(5),
        );
        defer commands.deinit();
        catalogs.auth_commands = &commands;

        var script: helpers.Scripted = .init(&.{});
        defer script.deinit();
        const core = try Core.init(testing.allocator, testing.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = loaded.models,
            .model = 1,
            .cwd = "/work",
        });
        defer core.deinit();
        var log: helpers.EventLog(protocol.Message) = .{ .skip = helpers.isState };
        defer log.deinit();
        try core.start();
        defer core.stop();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = try testing.allocator.dupe(u8, core.id) } });
        try log.waitFor(.response, 1);

        commands.start(authFailure(core));
        defer commands.stop();
        catalogs.run(core);
        try log.waitFor(.models, 1);
        try testing.expectEqualStrings("mock/s1", core.current("").model);
        try testing.expectEqual(0, catalogs.pending.items.len);
        try log.waitFor(.notice, 1);
    }
}

test "a catalog keeps at most its first models, with a notice" {
    var t: CatalogTest = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"data\":[");
    for (0..catalog.max_models + 10) |index| try body.print(
        testing.allocator,
        "{s}{{\"id\":\"m{d}\"}}",
        .{ if (index == 0) "" else ",", index },
    );
    try body.appendSlice(testing.allocator, "]}");
    try t.init(failing_head, .{ .body = body.items });
    defer t.deinit();
    try testing.expectEqualStrings(
        "the catalog of mock has more than 4096 models; jig keeps the first 4096",
        t.notices.items[0].text,
    );
    try testing.expectEqual(catalog.max_models + 1, t.catalogs.merged[0].models.len);
}

test "a provider whose name would leave the directory of the copies gets no catalog" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", "/cache");
    const settings: extension.Host.Settings = .{ .providers = &.{
        .{ .name = "../up", .url = "https://up.example/", .catalog = .{ .url = "models" } },
        .{ .name = "a\\b", .url = "https://ab.example/", .catalog = .{ .url = "models" } },
    } };
    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer catalogs.deinit();
    try testing.expectEqual(0, catalogs.states.len);
    try testing.expectEqual(2, notices.items.len);
    try testing.expectEqualStrings(
        "the catalog of ../up is not used: the name of its provider cannot name a file",
        notices.items[0].text,
    );
}

test "a model with the name fake that the config has is the one that starts" {
    var loaded: Loaded = undefined;
    try loaded.init(
        &.{},
        .{
            .providers = &.{
                .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "fake", .id = "mine" }} },
            },
        },
    );
    defer loaded.deinit();
    try testing.expectEqualStrings("mine", (try loaded.start("fake")).id);
}

test "the tools prompt shows its tool calls as one done group and then the answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    var fake: fake_provider.Fake = .{ .io = testing.io, .cwd = dir.root };
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = config.fake_provider, .provider = fake.asProvider() }},
        .registry = &dir.registry,
        .base_prompt = "system",
        .models = (&fake_model)[0..1],
        .model = 0,
        .cwd = dir.root,
    });
    defer core.deinit();
    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();
    try core.start();
    defer core.stop();
    const link = try core.connect(ui.deliveries(), null);
    defer link.close();
    try ui.attach(link.requests().mayBlock());
    defer ui.detach();
    try ui.awaitAttach();

    try ui.pane.editor.insert("tools");
    try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    {
        var watchdog: Watchdog(tui.Queue) = try .start(&ui.events);
        defer watchdog.stop();
        while (true) {
            _ = try ui.handle(try ui.events.getOne(testing.io));
            const items = ui.pane.feed.transcript.items.items;
            const last = if (items.len > 0) items[items.len - 1] else null;
            const answered = last != null and last.? == .assistant and std.mem.eql(
                u8,
                last.?.assistant.text.items,
                "done",
            );
            if (answered and ui.pane.feed.status.run == null) {
                break;
            }
        }
    }
    try testing.expectEqualStrings("ho", try dir.read("fake.txt"));

    var screen: Fixture = undefined;
    try screen.init(40, 240);
    defer screen.deinit();
    try ui.draw(screen.win);

    const expected = [_]struct { prefix: []const u8, suffix: []const u8 = "", user: bool = false }{
        .{ .prefix = "\u{2503} tools ", .user = true },
        .{ .prefix = "  running the tools " },
        .{ .prefix = "  \u{2713} write, read, edit, bash" },
        .{ .prefix = "  done " },
    };
    var found: usize = 0;
    var line: u16 = 0;
    while (line < screen.win.height and found < expected.len) : (line += 1) {
        const want = expected[found];
        const row = try screen.row(line, arena);
        if (!std.mem.startsWith(u8, row, want.prefix)) {
            continue;
        }
        try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, row, " "), want.suffix));
        if (want.user) {
            try testing.expect(!screen.style(2, line).bold);
            try testing.expectEqual(vaxis.Color.default, screen.style(0, line).bg);
        }
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

/// The rows that a TUI shows above its prompt after `prompt` ran, or after
/// the replay of a session when `prompt` is null.
fn shownRows(arena: std.mem.Allocator, core: *Core, prompt: ?[]const u8) ![]const []const u8 {
    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();
    const link = try core.connect(ui.deliveries(), null);
    defer link.close();
    try ui.attach(link.requests().mayBlock());
    defer ui.detach();
    if (prompt) |text| {
        try ui.awaitAttach();
        try ui.pane.editor.insert(text);
        try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    }
    {
        var watchdog: Watchdog(tui.Queue) = try .start(&ui.events);
        defer watchdog.stop();
        var running = false;
        var ended = false;
        while (!ended) {
            const event = try ui.events.getOne(testing.io);
            if (prompt == null) {
                ended = event == .core and event.core.message == .replay_end;
            } else if (event == .core and event.core.message == .status) {
                ended = running and event.core.message.status.run == null;
                running = event.core.message.status.run != null;
            }
            _ = try ui.handle(event);
        }
    }
    // Each call and its result shows.
    ui.pane.feed.transcript.setTools(.expanded);
    var screen: Fixture = undefined;
    try screen.init(40, 120);
    defer screen.deinit();
    try ui.draw(screen.win);
    // The last rows hold the prompt and the footer.
    const rows = try arena.alloc([]const u8, screen.win.height - 3 - ui.screen.footer_rows.len);
    for (rows, 0..) |*row, line| row.* = try screen.row(@intCast(line), arena);
    return rows;
}

test "a TUI that attaches to a core with an earlier session shows the same rows as the TUI that ran it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var state = testing.tmpDir(.{});
    defer state.cleanup();
    const id = "20260102T030405-0123abcd";

    var fake: fake_provider.Fake = .{ .io = testing.io, .cwd = dir.root };
    var options: Core.Options = .{
        .environ = .empty,
        .providers = &.{.{ .name = config.fake_provider, .provider = fake.asProvider() }},
        .registry = &.empty,
        .base_prompt = "system",
        .models = (&fake_model)[0..1],
        .model = 0,
        .cwd = dir.root,
    };

    const journal = try testing.allocator.create(Journal);
    try journal.create(testing.io, state.dir, id, dir.root);
    options.journal = journal;
    const before = before: {
        const core = try Core.init(testing.allocator, testing.io, options);
        defer core.deinit();
        try core.start();
        break :before try shownRows(arena, core, "tools");
    };

    const reopened = try testing.allocator.create(Journal);
    const loaded = try reopened.open(testing.allocator, testing.io, state.dir, id, null);
    options.journal = reopened;
    testing.allocator.free(loaded.id);
    testing.allocator.free(loaded.selection.?.model);
    options.history = loaded.history;
    const core = try Core.init(testing.allocator, testing.io, options);
    defer core.deinit();
    try core.start();
    const after = try shownRows(arena, core, null);

    var filled: usize = 0;
    for (before, after) |want, got| {
        try testing.expectEqualStrings(want, got);
        filled += @intFromBool(std.mem.trim(u8, want, " ").len > 0);
    }
    try testing.expect(filled >= 7);
}

test "sandbox seals launcher and checks command rules even without shims" {
    if (!sandbox.supported) return error.SkipZigTest;
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    const io = testing.io;
    const program = try temp.write("program", "launcher");
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TMPDIR", temp.root);
    try environ.put("PATH", "");
    const runtime_dir = try runtime.Runtime.create(testing.allocator, arena, io, &environ, "test-session", .{
        .program = program,
        .name = sandbox.launcher_name,
    });
    defer runtime.removeRoot(io, runtime_dir.root);

    const cases = [_]struct { []const sandbox.Command, bool }{
        .{ &.{}, false },
        .{ &.{.{ .name = "jig_test_missing_command", .decision = .{ .rules = .{} } }}, true },
    };
    for (cases) |case| {
        var problems: std.ArrayList(Core.Problem) = .empty;
        var shim_set: ?*shims.Shims = null;
        defer if (shim_set) |set| set.destroy();
        const spec: sandbox.Spec = .{ .write = .{ .allow = &.{"/"} }, .commands = case[0] };
        const limits = (try sandboxFor(
            testing.allocator,
            arena,
            io,
            .{ .cwd = temp.root, .runtime = runtime_dir, .environ = &environ, .specs = &.{spec} },
            &problems,
            &shim_set,
        )).?;
        defer if (limits.watch) |watch| watch.stop();
        try testing.expectEqualStrings(runtime_dir.launcher.?, limits.launcher.?);
        try testing.expect(!limits.policy.allows(.write, runtime_dir.launcher.?));
        // Where the socket cannot be bound, the attempt shows as a notice.
        const unbound = for (problems.items) |problem| {
            if (std.mem.find(u8, problem.text, "cannot make their shims") != null) break true;
        } else false;
        try testing.expectEqual(case[1], shim_set != null or unbound);
        try testing.expectEqual(shim_set != null, limits.hints != null);
    }
}

test "sandbox allows reading sessions_root at base rank so user rules can override it" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    const io = testing.io;
    try temp.tmp.dir.createDirPath(io, "sessions/proj/active/output");
    try temp.tmp.dir.createDirPath(io, "sessions/other");
    const root = try std.Io.Dir.path.join(arena, &.{ temp.root, "sessions" });
    const other_file = try std.Io.Dir.path.join(arena, &.{ root, "other", "s.jsonl" });
    const spill_file = try std.Io.Dir.path.join(arena, &.{ root, "proj", "active", "output", "out.txt" });
    const spill_dir = try std.Io.Dir.path.join(arena, &.{ root, "proj", "active", "output" });

    var problems: std.ArrayList([]const u8) = .empty;
    const default_sessions: sandbox.Spec = .{ .read = .{ .allow = &.{root} } };
    // Default: reading another session is allowed, writing is denied unless user allows it.
    const default_policy = try sandbox.build(arena, io, &.{ default_sessions, .{} }, .{
        .cwd = temp.root,
        .readable = &.{spill_dir},
    }, &problems);
    try testing.expect(default_policy.allows(.read, other_file));
    try testing.expect(default_policy.allows(.read, spill_file));
    try testing.expect(!default_policy.allows(.write, other_file));

    // User can deny reading sessions_root while active spill folder stays readable at fixed rank.
    const user_deny: sandbox.Spec = .{
        .read = .{ .deny = &.{root} },
        .write = .{ .allow = &.{root} },
    };
    const custom_policy = try sandbox.build(arena, io, &.{ default_sessions, user_deny }, .{
        .cwd = temp.root,
        .readable = &.{spill_dir},
    }, &problems);
    try testing.expect(!custom_policy.allows(.read, other_file));
    try testing.expect(custom_policy.allows(.read, spill_file));
    try testing.expect(custom_policy.allows(.write, other_file));
    try testing.expect(!custom_policy.allows(.write, spill_file));
}

test "resolveShims collects resolved executable paths for shimmed commands and skips writable ones" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    const io = testing.io;
    for ([_][]const u8{ "ro1", "ro2", "rw" }) |dir| try temp.tmp.dir.createDirPath(io, dir);
    for ([_][]const u8{ "ro1/target", "ro2/allowed_cmd", "ro1/denied_cmd", "rw/writable_cmd" }) |sub| {
        try temp.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "", .flags = .{ .permissions = .executable_file } });
    }
    try temp.tmp.dir.symLink(io, "target", "ro1/allowed_cmd", .{});
    try temp.tmp.dir.symLink(io, "rw", "rw_link", .{ .is_directory = true });
    try temp.tmp.dir.symLink(io, "../ro1/target", "rw/link_to_ro", .{});

    const ro1 = try std.Io.Dir.path.join(arena, &.{ temp.root, "ro1" });
    const ro2 = try std.Io.Dir.path.join(arena, &.{ temp.root, "ro2" });
    const rw = try std.Io.Dir.path.join(arena, &.{ temp.root, "rw" });
    const rw_link = try std.Io.Dir.path.join(arena, &.{ temp.root, "rw_link" });
    const path_env = try arena.print("{s}:{s}:{s}", .{ ro1, ro2, rw_link });

    var rules: std.ArrayList([]const u8) = .empty;
    const spec: sandbox.Spec = .{ .write = .{ .allow = &.{rw} } };
    const policy = try sandbox.build(arena, io, &.{spec}, .{ .cwd = temp.root }, &rules);
    const commands: []const sandbox.Command = &.{
        .{ .name = "allowed_cmd", .decision = .{ .rules = .{} } },
        .{ .name = "denied_cmd", .decision = .{ .deny = "nope" } },
        .{ .name = "writable_cmd", .decision = .{ .rules = .{} } },
        .{ .name = "link_to_ro", .decision = .{ .rules = .{} } },
    };
    var problems: std.ArrayList(Core.Problem) = .empty;
    const resolved = try resolveShims(arena, io, temp.root, path_env, &policy, commands, &problems);

    try testing.expectEqual(@as(usize, 2), resolved.names.len);
    try testing.expectEqualStrings("allowed_cmd", resolved.names[0]);
    try testing.expectEqualStrings("denied_cmd", resolved.names[1]);
    try testing.expectEqual(@as(usize, 3), resolved.blocked_exec.len);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro1, "target" }), resolved.blocked_exec[0]);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro2, "allowed_cmd" }), resolved.blocked_exec[1]);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro1, "denied_cmd" }), resolved.blocked_exec[2]);
    try testing.expectEqual(@as(usize, 2), problems.items.len);
}

test "loadSettings runs init.lua with jig.paths available" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    const io = testing.io;
    _ = try temp.write("cfg/jig/init.lua",
        \\assert(type(jig.paths.config) == "string")
        \\jig.mcp["work"] = { url = "https://mcp.example.com/mcp" }
        \\jig.providers["acme"] = { url = "https://llm.example/${TENANT}/v1/" }
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const settings = try loadSettings(testing.allocator, arena, io, &env, temp.root, &err.writer);
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(@as(usize, 1), settings.mcp.len);
    try testing.expectEqualStrings("work", settings.mcp[0].name);
    try testing.expectEqualStrings("https://mcp.example.com/mcp", settings.mcp[0].transport.http.url);
    const acme = for (settings.providers) |provider| {
        if (std.mem.eql(u8, provider.name, "acme")) break provider;
    } else return error.NoProvider;
    try testing.expectEqualStrings("https://llm.example/${TENANT}/v1/", acme.url);
}

test "without init.lua the settings hold the built-in providers" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const settings = try loadSettings(testing.allocator, arena, testing.io, &env, temp.root, &err.writer);
    try testing.expectEqual(config.builtin_providers.len, settings.providers.len);
    try testing.expectEqual(@as(usize, 0), settings.mcp.len);
}

test "loadSettings writes init.lua errors" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    _ = try temp.write("cfg/jig/init.lua",
        \\local answer = 42
        \\error("stop here")
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    _ = try loadSettings(testing.allocator, arena, testing.io, &env, temp.root, &err.writer);
    try testing.expectEqualStrings("init.lua:2: stop here\n", err.written());
}

test "each place limits write and bash to its own directory when the rules allow writes in \".\"" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const arena = temp.arena();
    const io = testing.io;
    try temp.tmp.dir.createDirPath(io, "a");
    try temp.tmp.dir.createDirPath(io, "b");
    const dir_a = try temp.path("a");
    const dir_b = try temp.path("b");

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TMPDIR", temp.root);
    try environ.put("PATH", "/bin:/usr/bin");
    const runtime_dir: ?runtime.Runtime = if (sandbox.supported)
        try runtime.Runtime.create(testing.allocator, arena, io, &environ, "test-session", .{
            .program = try helpers.builtJig(arena),
            .name = sandbox.launcher_name,
        })
    else
        null;
    defer if (runtime_dir) |staged| runtime.removeRoot(io, staged.root);
    var problems: std.ArrayList(Core.Problem) = .empty;
    var shim_set: ?*shims.Shims = null;
    var limits = (try sandboxFor(testing.allocator, arena, io, .{
        .cwd = dir_a,
        .runtime = runtime_dir,
        .environ = &environ,
        .specs = &.{.{ .write = .{ .allow = &.{"."} } }},
    }, &problems, &shim_set)).?;
    defer if (limits.watch) |watch| watch.stop();

    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = dir_a,
        .context_cache = &context_cache,
        .skill_cache = &skill_cache,
    };
    var session_env: SessionEnv = .{
        .gpa = testing.allocator,
        .io = io,
        .environ = &environ,
        .limits = &limits,
        .prompt_source = &prompt_source,
        .skill_specs = &.{},
        .agent_dirs = &.{},
        .agent_settings = &.{},
    };
    defer session_env.deinit();
    const places = session_env.builder();
    const b = try places.build(places.ctx, dir_b);
    defer places.free(places.ctx, b);
    try testing.expect(std.mem.find(u8, b.prompt.?.sandbox, dir_b) != null);

    const cases = [_]struct { place: *const sandbox.Sandbox, own: []const u8, other: []const u8 }{
        .{ .place = &limits, .own = "a", .other = "b" },
        .{ .place = b.sandbox.?, .own = "b", .other = "a" },
    };
    for (cases) |case| {
        temp.sandbox = case.place;
        const own = try arena.print("{s}/{s}/from_{s}.txt", .{ temp.root, case.own, case.own });
        const other = try arena.print("{s}/{s}/from_{s}.txt", .{ temp.root, case.other, case.own });
        try testing.expect(!temp.call("write", .{ .path = own, .content = "own" }).is_error);
        try testing.expect(temp.call("write", .{ .path = other, .content = "other" }).is_error);
        if (!sandbox.supported) continue;
        const script = try arena.print("echo own > {s}.sh; echo other > {s}.sh", .{ own, other });
        _ = temp.call("bash", .{ .command = script, .timeout = 20, .cwd = temp.root });
        const written = try arena.print("{s}/from_{s}.txt.sh", .{ case.own, case.own });
        try testing.expectEqualStrings("own\n", try temp.read(written));
        const denied = try arena.print("{s}/from_{s}.txt.sh", .{ case.other, case.own });
        try testing.expectError(error.FileNotFound, temp.tmp.dir.statFile(io, denied, .{}));
    }
}

test "a place has the problems, skills, agents and default model of its directory" {
    var temp = try tools.TestDir.init();
    defer temp.deinit();
    const io = testing.io;
    const dir_a = try std.Io.Dir.path.join(temp.arena(), &.{ temp.root, "proj_a" });
    const dir_b = try std.Io.Dir.path.join(temp.arena(), &.{ temp.root, "proj_b" });
    try temp.tmp.dir.createDirPath(io, "proj_a");
    try temp.tmp.dir.createDirPath(io, "proj_b/.jig/agents");
    try temp.tmp.dir.createDirPath(io, "proj_b/.jig/skills/zig");
    try temp.tmp.dir.createDirPath(io, "proj_b/.agents/skills/zig");
    _ = try temp.write("proj_b/.jig/agents/default.md",
        \\---
        \\model: fake/narrow
        \\thinking: low
        \\---
    );
    _ = try temp.write("proj_b/.jig/agents/bare.md", "Help out.");
    _ = try temp.write("proj_b/.jig/agents/helper.md",
        \\---
        \\name: helper
        \\description: Helper child agent
        \\---
        \\Help out.
    );
    const skill = "---\nname: zig\ndescription: Zig.\n---\n";
    _ = try temp.write("proj_b/.jig/skills/zig/SKILL.md", skill);
    _ = try temp.write("proj_b/.agents/skills/zig/SKILL.md", skill);

    var env_map: std.process.Environ.Map = .init(temp.arena());
    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = dir_a,
        .context_cache = &context_cache,
        .skill_cache = &skill_cache,
    };
    var session_env: SessionEnv = .{
        .gpa = testing.allocator,
        .io = io,
        .environ = &env_map,
        .limits = null,
        .prompt_source = &prompt_source,
        .skill_specs = &.{ ".jig/skills", ".agents/skills" },
        .agent_dirs = &.{".jig/agents"},
        .agent_settings = &.{},
    };
    defer session_env.deinit();
    const places = session_env.builder();

    const b = try places.build(places.ctx, dir_b);
    defer places.free(places.ctx, b);
    try testing.expectEqualStrings(dir_b, b.cwd);
    try testing.expectEqualStrings(dir_b, b.prompt.?.cwd);
    try testing.expect(b.read.eql(.initMany(&.{ .agents, .skills })));
    try testing.expectEqual(2, b.problems.len);
    try testing.expectEqual(.agents, b.problems[0].source);
    try testing.expect(std.mem.find(u8, b.problems[0].text, "bare") != null);
    try testing.expectEqual(.skills, b.problems[1].source);
    try testing.expect(std.mem.startsWith(u8, b.problems[1].text, "the skill zig is in more than one place"));
    try testing.expectEqualStrings("fake/narrow", b.agents.?.root_agent.?.model.?);
    try testing.expectEqual(.low, b.agents.?.root_agent.?.thinking.?);
    try testing.expectEqualStrings("Helper child agent", b.agents.?.find("helper").?.description);

    const a = try places.build(places.ctx, dir_a);
    defer places.free(places.ctx, a);
    try testing.expectEqual(0, a.problems.len);
    try testing.expectEqual(null, a.agents.?.find("helper"));
    try testing.expectEqual(null, a.agents.?.root_agent.?.model);
}

test "jig --help prints the usage and an unknown flag fails" {
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = try tmp.env(arena);
    const exe = try helpers.builtJig(arena);

    for ([_][]const []const u8{
        &.{ exe, "--help" },
        &.{ exe, "-h" },
        &.{ exe, "serve", "--help" },
        &.{ exe, "--model", "fake", "--help" },
    }) |argv| {
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .environ_map = &env });
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try testing.expect(std.mem.startsWith(u8, result.stdout, "Usage:"));
        try testing.expectEqualStrings("", result.stderr);
    }

    const result = try std.process.run(arena, testing.io, .{ .argv = &.{ exe, "--bogus" }, .environ_map = &env });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try testing.expect(std.mem.find(u8, result.stderr, "unknown argument: --bogus") != null);
    try testing.expect(std.mem.find(u8, result.stderr, "jig --help") != null);
}

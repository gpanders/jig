//! Command-line interface for `jig session <subcommand>`.
//! Talks to live jig cores through `client.zig` without importing the TUI.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("../base/cli.zig");
const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");
const client = @import("client.zig");

pub const exit_ok: u8 = 0;
pub const exit_err: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_timeout: u8 = 124;

pub const usage =
    \\Usage:
    \\  jig session ls [--all] [--cwd DIR] [--limit N] [--json]
    \\  jig session start [--cwd DIR] [--session ID] [--title T] [--model M]
    \\                    [--thinking L] [--no-init] [--lua FILE] [--no-session]
    \\                    [--log-dir DIR] [--timeout SEC] [--json]
    \\  jig session status TARGET [--timeout SEC] [--json]
    \\  jig session inspect TARGET [--agent AGENT] [--full] [--timeout SEC] [--json]
    \\  jig session send TARGET [TEXT] [--stdin] [--agent AGENT] [--name NAME]
    \\                   [--no-run] [--interrupt] [--wait] [--until COND]
    \\                   [--timeout SEC] [--json]
    \\  jig session tail TARGET [--agent AGENT] [--turns N] [--limit N] [--tools]
    \\                   [--timeout SEC] [--json]
    \\  jig session wait TARGET [--agent AGENT] [--until COND] [--timeout SEC] [--json]
    \\  jig session events TARGET [--agent AGENT] [--timeout SEC]
    \\  jig session interrupt TARGET [--agent AGENT] [--timeout SEC] [--json]
    \\  jig session title TARGET TITLE [--agent AGENT] [--timeout SEC] [--json]
    \\  jig session restart TARGET [--force|--cancel] [--timeout SEC] [--json]
    \\  jig session stop TARGET [--timeout SEC] [--json]
    \\  jig session rpc TARGET METHOD [PARAMS_JSON] [--attach] [--timeout SEC]
    \\
    \\Run `jig session <subcommand> --help` for subcommand options and defaults.
    \\
    \\Targets:
    \\  SESSION | SUBSTRING | SESSION/N | unix://PATH
    \\
    \\Exit codes:
    \\  0    success
    \\  1    operational or RPC error
    \\  2    invalid arguments
    \\  124  timeout expired
    \\
;

const Subcommand = enum {
    ls,
    start,
    status,
    inspect,
    send,
    tail,
    wait,
    events,
    interrupt,
    title,
    restart,
    stop,
    rpc,
};

pub const Context = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    stdin: *Io.Reader,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    exe_override: ?[]const u8 = null,
};

/// Entry point invoked from `main.zig` for `jig session ...`.
pub fn command(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    args: []const []const u8,
) !u8 {
    var in_buf: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    var err_buf: [2048]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
    defer stderr.interface.flush() catch {};

    var ctx: Context = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .env = env,
        .cwd = cwd,
        .stdin = &stdin.interface,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    };
    return run(&ctx, args);
}

/// Runs `jig session <args...>` against injected streams for testing and reuse.
pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        try ctx.stderr.writeAll(usage);
        return exit_usage;
    }
    if (cli.isHelp(args[0])) {
        try ctx.stdout.writeAll(usage);
        return exit_ok;
    }
    const sub = std.meta.stringToEnum(Subcommand, args[0]) orelse {
        try ctx.stderr.print("jig session: unknown subcommand '{s}' (see jig session --help)\n", .{args[0]});
        return exit_usage;
    };
    const rest = args[1..];
    return switch (sub) {
        .ls => cmdLs(ctx, rest),
        .start => cmdStart(ctx, rest),
        .status => cmdStatus(ctx, rest),
        .inspect => cmdInspect(ctx, rest),
        .send => cmdSend(ctx, rest),
        .tail => cmdTail(ctx, rest),
        .wait => cmdWait(ctx, rest),
        .events => cmdEvents(ctx, rest),
        .interrupt => cmdInterrupt(ctx, rest),
        .title => cmdTitle(ctx, rest),
        .restart => cmdRestart(ctx, rest),
        .stop => cmdStop(ctx, rest),
        .rpc => cmdRpc(ctx, rest),
    };
}

fn ParseOutcome(comptime T: type) type {
    return union(enum) {
        ok: cli.Parsed(T),
        exit: u8,
    };
}

fn parseSubcommand(
    comptime T: type,
    ctx: *Context,
    args: []const []const u8,
    comptime cmd_name: []const u8,
    comptime summary: []const u8,
) !ParseOutcome(T) {
    var diag: cli.Diagnostic = .{};
    const parsed = cli.parse(T, args, .{}, &diag) catch {
        try diag.write(ctx.stderr, cmd_name);
        return .{ .exit = exit_usage };
    };
    if (parsed.help) {
        try cli.writeHelp(T, ctx.stdout, cmd_name, summary, "");
        return .{ .exit = exit_ok };
    }
    return .{ .ok = parsed };
}

fn resolveTarget(ctx: *Context, raw: []const u8) !?client.ResolvedTarget {
    const parent = runtime.runtimeParent(ctx.arena, ctx.io, ctx.env) catch |err| {
        try ctx.stderr.print("jig session: cannot determine runtime directory: {t}\n", .{err});
        return null;
    };
    var matches: std.ArrayList([]const u8) = .empty;
    return client.resolveLive(ctx.arena, ctx.io, parent, raw, &matches) catch |err| {
        switch (err) {
            error.EmptyTarget => try ctx.stderr.writeAll("jig session: empty session target\n"),
            error.NotFound => try ctx.stderr.print("jig session: no live session matching '{s}'\n", .{raw}),
            error.InsecureRuntimeDir => try ctx.stderr.print(
                "jig session: runtime directory '{s}' is not private to this user\n",
                .{parent},
            ),
            error.Ambiguous => {
                try ctx.stderr.print("jig session: ambiguous session '{s}':\n", .{raw});
                for (matches.items) |id| try ctx.stderr.print("  {s}\n", .{id});
            },
            error.OutOfMemory => return error.OutOfMemory,
        }
        return null;
    };
}

fn connectTarget(ctx: *Context, socket_path: []const u8) !?*client.Conn {
    return client.Conn.connect(ctx.gpa, ctx.io, socket_path) catch |err| {
        try ctx.stderr.print("jig session: cannot connect to '{s}': {t}\n", .{ socket_path, err });
        return null;
    };
}

fn reportCallError(ctx: *Context, conn: ?*const client.Conn, op: []const u8, err: client.CallError) !u8 {
    switch (err) {
        error.Timeout => {
            try ctx.stderr.print("jig session: {s}: timed out\n", .{op});
            return exit_timeout;
        },
        error.RpcError => {
            if (conn) |c| if (c.last_error) |rpc_err| {
                if (rpc_err.message.len > 0) {
                    try ctx.stderr.print("jig session: {s}: {s}: {s}\n", .{
                        op,
                        @tagName(rpc_err.code),
                        rpc_err.message,
                    });
                } else {
                    try ctx.stderr.print("jig session: {s}: {s}\n", .{ op, @tagName(rpc_err.code) });
                }
                return exit_err;
            };
            try ctx.stderr.print("jig session: {s}: rpc error\n", .{op});
            return exit_err;
        },
        error.Disconnected => {
            try ctx.stderr.print("jig session: {s}: connection closed by core\n", .{op});
            return exit_err;
        },
        error.ProtocolError => {
            try ctx.stderr.print(
                "jig session: {s}: protocol mismatch with running core " ++
                    "(restart the core if it runs an older jig binary)\n",
                .{op},
            );
            return exit_err;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.stderr.print("jig session: {s}: {t}\n", .{ op, err });
            return exit_err;
        },
    }
}

fn writeJsonLine(writer: *Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}

const AgentTarget = struct {
    socket: []const u8,
    conn: *client.Conn,
    /// The session with its agents, jobs and open dialogs.
    status: protocol.Status,
    agent_id: []const u8,

    const OpenResult = union(enum) {
        ok: AgentTarget,
        exit: u8,
    };

    fn open(ctx: *Context, raw: []const u8, agent_flag: ?[]const u8, timeout_ms: u64) !OpenResult {
        const agent_spec: ?client.AgentSpec = if (agent_flag) |flag|
            client.parseAgentSpec(flag) catch {
                try ctx.stderr.print("jig session: invalid --agent '{s}'\n", .{flag});
                return .{ .exit = exit_usage };
            }
        else
            null;
        const resolved = (try resolveTarget(ctx, raw)) orelse return .{ .exit = exit_err };
        const conn = (try connectTarget(ctx, resolved.socket)) orelse return .{ .exit = exit_err };
        errdefer conn.close();

        const request: protocol.StatusRequest = .{ .agents = true, .jobs = true, .dialogs = true };
        const status = conn.statusFull(ctx.gpa, request, timeout_ms) catch |err| {
            const code = try reportCallError(ctx, conn, "status", err);
            conn.close();
            return .{ .exit = code };
        };
        errdefer status.deinit(ctx.gpa);

        const agent_id = try client.resolveAgentId(
            ctx.arena,
            status.session.id,
            agent_spec,
            resolved.agent_num,
        );
        return .{ .ok = .{
            .socket = resolved.socket,
            .conn = conn,
            .status = status,
            .agent_id = agent_id,
        } };
    }

    fn deinit(self: *AgentTarget, gpa: Allocator) void {
        self.status.deinit(gpa);
        self.conn.close();
        self.* = undefined;
    }
};

/// A core that `jig session` reaches without attaching, so that it can stop
/// or restart a core from another build.
const ConnectedTarget = struct {
    id: []const u8,
    socket: []const u8,
    conn: *client.Conn,

    const OpenResult = union(enum) {
        ok: ConnectedTarget,
        exit: u8,
    };

    fn open(ctx: *Context, raw: []const u8) !OpenResult {
        const resolved = (try resolveTarget(ctx, raw)) orelse return .{ .exit = exit_err };
        const conn = (try connectTarget(ctx, resolved.socket)) orelse return .{ .exit = exit_err };
        return .{ .ok = .{
            .id = if (resolved.id.len > 0) resolved.id else resolved.socket,
            .socket = resolved.socket,
            .conn = conn,
        } };
    }

    fn deinit(self: *ConnectedTarget) void {
        self.conn.close();
        self.* = undefined;
    }
};

const LsOpts = struct {
    all: bool = false,
    cwd: ?[]const u8 = null,
    limit: u32 = 0,
    json: bool = false,

    pub const cli_spec = .{
        .flags = .{
            .all = .{ .short = 'a', .help = "include saved sessions from disk" },
            .cwd = .{ .value = "DIR", .help = "filter to sessions in DIR" },
            .limit = .{ .value = "N", .help = "show at most N sessions (0 = unlimited)" },
            .json = .{ .help = "output JSON array" },
        },
    };
};

const LsRow = struct {
    id: []const u8,
    cwd: []const u8,
    title: []const u8,
    preview: []const u8,
    state: []const u8,
    activity: []const u8,
    jobs: u32,
    live: bool,
    locked: bool,
    socket: ?[]const u8,
};

fn cmdLs(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        LsOpts,
        ctx,
        args,
        "jig session ls",
        "Lists live cores (and saved sessions on disk with --all).\n" ++
            "State values: idle, running, waiting (dialog open), failed, saved.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;

    const parent = runtime.runtimeParent(ctx.arena, ctx.io, ctx.env) catch |err| {
        try ctx.stderr.print("jig session ls: cannot determine runtime directory: {t}\n", .{err});
        return exit_err;
    };
    const all_rows = collectLsRows(ctx, parent, opts.all, opts.cwd) catch |err| switch (err) {
        error.InsecureRuntimeDir => {
            try ctx.stderr.print("jig session ls: runtime directory '{s}' is not private to this user\n", .{parent});
            return exit_err;
        },
        else => return err,
    };
    const rows = if (opts.limit > 0 and all_rows.len > opts.limit) all_rows[0..opts.limit] else all_rows;

    if (opts.json) {
        try writeJsonLine(ctx.stdout, rows);
        return exit_ok;
    }
    if (rows.len == 0) {
        try ctx.stdout.writeAll("(no sessions)\n");
        return exit_ok;
    }
    for (rows) |row| {
        const label = if (row.title.len > 0) row.title else row.preview;
        if (row.live) {
            try ctx.stdout.print("{s}\t{s}\tjobs={d}\t{s}\t{s}\n", .{
                row.id,
                row.state,
                row.jobs,
                label,
                row.cwd,
            });
        } else {
            try ctx.stdout.print("{s}\t{s}\t-\t{s}\t{s}\n", .{ row.id, row.state, label, row.cwd });
        }
    }
    return exit_ok;
}

fn collectLsRows(
    ctx: *Context,
    parent: []const u8,
    show_all: bool,
    cwd_filter: ?[]const u8,
) ![]LsRow {
    const canonical_filter: ?[]const u8 = if (cwd_filter) |dir|
        Io.Dir.cwd().realPathFileAlloc(ctx.io, dir, ctx.arena) catch dir
    else
        null;

    const cores = try client.listLiveCoresVerified(ctx.arena, ctx.io, parent);
    var live_map: std.StringHashMapUnmanaged(LsRow) = .empty;
    var rows: std.ArrayList(LsRow) = .empty;

    for (cores) |core| {
        const info = client.probeStatus(ctx.gpa, ctx.io, core.socket, 1000) catch continue;
        defer info.deinit(ctx.gpa);
        const id = if (info.id.len > 0) try ctx.arena.dupe(u8, info.id) else core.id;
        const cwd = try ctx.arena.dupe(u8, info.cwd);
        if (canonical_filter) |wanted| {
            const actual = Io.Dir.cwd().realPathFileAlloc(ctx.io, cwd, ctx.arena) catch cwd;
            if (!std.mem.eql(u8, actual, wanted)) continue;
        }
        const row: LsRow = .{
            .id = id,
            .cwd = cwd,
            .title = try ctx.arena.dupe(u8, info.title),
            .preview = try ctx.arena.dupe(u8, info.preview),
            .state = @tagName(info.state),
            .activity = try ctx.arena.dupe(u8, info.activity),
            .jobs = info.jobs,
            .live = true,
            .locked = false,
            .socket = core.socket,
        };
        try live_map.put(ctx.arena, id, row);
        try rows.append(ctx.arena, row);
    }

    if (show_all) {
        const sessions_root: ?[]const u8 = session_dirs.root(ctx.arena, ctx.env) catch null;
        if (sessions_root) |root| {
            const saved = try session_list.list(ctx.gpa, ctx.io, root, null, cwd_filter, &.{});
            defer session_list.freeEntries(ctx.gpa, saved);
            for (saved) |entry| {
                if (live_map.contains(entry.id)) continue;
                try rows.append(ctx.arena, .{
                    .id = try ctx.arena.dupe(u8, entry.id),
                    .cwd = try ctx.arena.dupe(u8, entry.cwd),
                    .title = try ctx.arena.dupe(u8, entry.title),
                    .preview = try ctx.arena.dupe(u8, entry.preview),
                    .state = "saved",
                    .activity = "",
                    .jobs = 0,
                    .live = false,
                    .locked = entry.locked,
                    .socket = null,
                });
            }
        }
    }

    std.sort.heap(LsRow, rows.items, {}, lsRowOrder);
    return rows.items;
}

fn lsRowOrder(_: void, a: LsRow, b: LsRow) bool {
    if (a.live != b.live) return a.live;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

const StartOpts = struct {
    cwd: ?[]const u8 = null,
    session: ?[]const u8 = null,
    title: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    no_init: bool = false,
    lua: ?[]const u8 = null,
    no_session: bool = false,
    log_dir: ?[]const u8 = null,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .flags = .{
            .cwd = .{ .value = "DIR", .help = "working directory for the core (default: current directory)" },
            .session = .{ .value = "ID", .help = "resume saved session ID" },
            .title = .{ .value = "TEXT", .help = "set session title after startup" },
            .model = .{ .value = "NAME", .help = "starting model" },
            .thinking = .{ .value = "LEVEL", .help = "off, low, medium, high, or max" },
            .no_init = .{ .help = "skip init.lua" },
            .lua = .{ .short = 'l', .value = "FILE", .help = "run the Lua FILE after init.lua" },
            .no_session = .{ .help = "do not write a session journal to disk" },
            .log_dir = .{ .value = "DIR", .help = "write the log of the session to a file in DIR" },
            .timeout = .{ .value = "SEC", .help = "startup timeout in seconds (default: 15)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdStart(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        StartOpts,
        ctx,
        args,
        "jig session start",
        "Starts a detached `jig serve` core and waits until its socket accepts connections.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;

    const log_dir: ?[]const u8 = if (opts.log_dir) |path|
        try Io.Dir.path.resolve(ctx.arena, &.{ ctx.cwd, path })
    else
        null;
    var reason: []const u8 = "";
    const started = client.startDetached(ctx.gpa, ctx.arena, ctx.io, ctx.env, .{
        .cwd = opts.cwd orelse ctx.cwd,
        .exe = ctx.exe_override,
        .session_id = opts.session,
        .title = opts.title,
        .model = opts.model,
        .thinking = opts.thinking,
        .no_init = opts.no_init,
        .lua = if (opts.lua) |path| try Io.Dir.path.resolve(ctx.arena, &.{ ctx.cwd, path }) else null,
        .no_session = opts.no_session,
        .log_dir = log_dir,
        .timeout_ms = if (opts.timeout) |t| t.ms else client.default_start_timeout_ms,
    }, &reason) catch |err| switch (err) {
        error.CoreExited => {
            if (reason.len == 0) reason = if (log_dir) |path|
                try ctx.arena.print("see the logs in {s}", .{path})
            else
                "it exited without an error message";
            try ctx.stderr.print("jig session start: the core did not start: {s}\n", .{reason});
            return exit_err;
        },
        error.Timeout => {
            try ctx.stderr.writeAll("jig session start: timed out waiting for core socket\n");
            return exit_timeout;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.stderr.print("jig session start: failed to start core: {t}\n", .{err});
            return exit_err;
        },
    };
    defer started.info.deinit(ctx.gpa);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .id = started.info.id,
            .cwd = started.info.cwd,
            .title = started.info.title,
            .preview = started.info.preview,
            .state = @tagName(started.info.state),
            .activity = started.info.activity,
            .jobs = started.info.jobs,
            .socket = started.socket,
            .pid = started.pid,
        });
        return exit_ok;
    }
    try ctx.stdout.print("{s}\tpid={d}\tsocket={s}\n", .{ started.info.id, started.pid, started.socket });
    return exit_ok;
}

const StatusOpts = struct {
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdStatus(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        StatusOpts,
        ctx,
        args,
        "jig session status",
        "Queries one core via the unattached `status` RPC.\n" ++
            "State values: idle, running, waiting (dialog open), failed.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    const resolved = (try resolveTarget(ctx, parsed.positional(0).?)) orelse return exit_err;
    const conn = (try connectTarget(ctx, resolved.socket)) orelse return exit_err;
    defer conn.close();

    const info = conn.status(ctx.gpa, timeout_ms) catch |err| return reportCallError(ctx, conn, "status", err);
    defer info.deinit(ctx.gpa);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .id = info.id,
            .cwd = info.cwd,
            .title = info.title,
            .preview = info.preview,
            .state = @tagName(info.state),
            .activity = info.activity,
            .jobs = info.jobs,
            .socket = resolved.socket,
        });
        return exit_ok;
    }
    try ctx.stdout.print("id:       {s}\nstate:    {s}\njobs:     {d}\n", .{
        info.id,
        @tagName(info.state),
        info.jobs,
    });
    if (info.title.len > 0) try ctx.stdout.print("title:    {s}\n", .{info.title});
    if (info.activity.len > 0) try ctx.stdout.print("activity: {s}\n", .{info.activity});
    try ctx.stdout.print("cwd:      {s}\nsocket:   {s}\n", .{ info.cwd, resolved.socket });
    return exit_ok;
}

const InspectOpts = struct {
    agent: ?[]const u8 = null,
    full: bool = false,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .full = .{ .help = "include full model catalog and job result bodies in --json" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

const CompactJob = struct {
    id: []const u8,
    agent: []const u8,
    call_id: []const u8,
    tool: []const u8,
    summary: []const u8,
    progress: []const u8,
    started_ms: i64,
    status: ?protocol.Job.Status,
    ended_ms: ?i64,
};

fn cmdInspect(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        InspectOpts,
        ctx,
        args,
        "jig session inspect",
        "Returns session details, agents, jobs, and open dialogs.\n" ++
            "Default --json omits the full model catalog and completed job result bodies.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    const agent_spec: ?client.AgentSpec = if (opts.agent) |flag|
        client.parseAgentSpec(flag) catch {
            try ctx.stderr.print("jig session inspect: invalid --agent '{s}'\n", .{flag});
            return exit_usage;
        }
    else
        null;

    const resolved = (try resolveTarget(ctx, parsed.positional(0).?)) orelse return exit_err;
    const conn = (try connectTarget(ctx, resolved.socket)) orelse return exit_err;
    defer conn.close();

    const agent_id: ?[]const u8 = blk: {
        const number: ?u32 = if (agent_spec) |spec| switch (spec) {
            .id => |id| break :blk id,
            .number => |num| num,
        } else resolved.agent_num;
        const num = number orelse break :blk null;
        if (num == 0) break :blk null;
        if (resolved.id.len > 0) break :blk try client.agentIdFor(ctx.arena, resolved.id, num);
        const info = conn.status(ctx.gpa, timeout_ms) catch |err| return reportCallError(ctx, conn, "status", err);
        defer info.deinit(ctx.gpa);
        break :blk try client.agentIdFor(ctx.arena, info.id, num);
    };

    const reported = conn.statusFull(ctx.gpa, .{
        .agent = agent_id,
        .details = true,
        .agents = true,
        .jobs = true,
        .dialogs = true,
        .models = opts.full,
        .usage = true,
    }, timeout_ms) catch |err| return reportCallError(ctx, conn, "status", err);
    defer reported.deinit(ctx.gpa);

    const details = reported.details orelse {
        try ctx.stderr.writeAll("jig session inspect: core omitted agent details\n");
        return exit_err;
    };
    const agents_list = reported.agents orelse &.{};
    const jobs_list = reported.jobs orelse &.{};
    const dialogs_list = reported.dialogs orelse &.{};

    if (opts.json) {
        try writeInspectJson(ctx, resolved.socket, reported, details, agents_list, jobs_list, dialogs_list, opts.full);
        return exit_ok;
    }
    try ctx.stdout.print("session:  {s} (pid {d})\nagent:    {s}\nmodel:    {s}\ncwd:      {s}\n", .{
        details.session_id,
        details.pid,
        details.agent_id,
        details.model,
        details.cwd,
    });
    try ctx.stdout.print("agents:   {d} total, {d} active\njobs:     {d} running, {d} total\ndialogs:  {d}\n", .{
        details.agents,
        details.active_agents,
        details.running_jobs,
        details.total_jobs,
        dialogs_list.len,
    });
    for (agents_list) |snap| {
        const state_str = if (snap.state.started_ms != null) "running" else "idle";
        try ctx.stdout.print("  agent {s} [{s}] {s}\n", .{ snap.agent.id, state_str, snap.agent.title });
    }
    for (jobs_list) |job| {
        const st = if (job.status) |s| @tagName(s) else "running";
        try ctx.stdout.print("  job   {s} [{s}] {s}: {s}\n", .{ job.id, st, job.tool, job.summary });
    }
    return exit_ok;
}

fn writeInspectJson(
    ctx: *Context,
    socket: []const u8,
    reported: protocol.Status,
    details: protocol.AgentDetails,
    agents_list: []const protocol.AgentSnapshot,
    jobs_list: []const protocol.Job,
    dialogs_list: []const protocol.Dialog,
    full: bool,
) !void {
    if (full) {
        try writeJsonLine(ctx.stdout, .{
            .socket = socket,
            .session = .{
                .id = reported.session.id,
                .cwd = reported.session.cwd,
                .model = details.model,
                .level = details.level,
                .models = reported.models orelse &.{},
            },
            .details = details,
            .usage = reported.usage,
            .agents = agents_list,
            .jobs = jobs_list,
            .dialogs = dialogs_list,
        });
        return;
    }
    const compact_jobs = try ctx.arena.alloc(CompactJob, jobs_list.len);
    for (jobs_list, compact_jobs) |job, *dst| {
        dst.* = .{
            .id = job.id,
            .agent = job.agent,
            .call_id = job.call_id,
            .tool = job.tool,
            .summary = job.summary,
            .progress = job.progress,
            .started_ms = job.started_ms,
            .status = job.status,
            .ended_ms = job.ended_ms,
        };
    }
    try writeJsonLine(ctx.stdout, .{
        .socket = socket,
        .session = .{
            .id = reported.session.id,
            .cwd = reported.session.cwd,
            .model = details.model,
            .level = details.level,
        },
        .details = details,
        .usage = reported.usage,
        .agents = agents_list,
        .jobs = compact_jobs,
        .dialogs = dialogs_list,
    });
}

const SendOpts = struct {
    stdin: bool = false,
    agent: ?[]const u8 = null,
    name: ?[]const u8 = null,
    visibility: ?protocol.PostVisibility = null,
    data: ?[]const u8 = null,
    no_run: bool = false,
    interrupt: bool = false,
    wait: bool = false,
    until: client.WaitCondition = .any,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{
            .{ .name = "TARGET" },
            .{ .name = "TEXT", .required = false },
        },
        .flags = .{
            .stdin = .{ .help = "read text from standard input" },
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .name = .{ .value = "NAME", .help = "send a post named NAMESPACE.NAME instead of a user prompt" },
            .visibility = .{ .value = "VIS", .help = "post visibility: both, user, or agent" },
            .data = .{ .value = "JSON", .help = "attach structured JSON data to a post" },
            .no_run = .{ .help = "deliver a post at the agent's next turn without starting one" },
            .interrupt = .{ .help = "steer an active turn immediately instead of queueing" },
            .wait = .{ .help = "block until the turn finishes (default --until: any)" },
            .until = .{ .value = "COND", .help = "quiescent, idle, dialog, failed, or any" },
            .timeout = .{ .value = "SEC", .help = "timeout in seconds (default: 10 without --wait; none with --wait)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdSend(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        SendOpts,
        ctx,
        args,
        "jig session send",
        "Submits a prompt (or a post with --name, --visibility, or --data) to TARGET. " ++
            "Reads stdin when --stdin is set or TEXT is omitted without --data.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const is_post = opts.name != null or opts.visibility != null or opts.data != null;
    if (opts.no_run and !is_post) {
        try ctx.stderr.writeAll("jig session send: --no-run requires --name, --visibility, or --data\n");
        return exit_usage;
    }
    if (opts.no_run and opts.interrupt) {
        try ctx.stderr.writeAll("jig session send: --no-run cannot be combined with --interrupt\n");
        return exit_usage;
    }
    if (opts.no_run and opts.wait) {
        try ctx.stderr.writeAll("jig session send: --no-run cannot be combined with --wait\n");
        return exit_usage;
    }
    if (opts.name) |name| if (!protocol.isPostName(name)) {
        try ctx.stderr.writeAll("jig session send: --name must be NAMESPACE.NAME, and the namespace jig is reserved\n");
        return exit_usage;
    };
    const data_json: protocol.Json = if (opts.data) |raw| blk: {
        const value = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, raw, .{}) catch {
            try ctx.stderr.writeAll("jig session send: --data must be valid JSON\n");
            return exit_usage;
        };
        if (value == .null) {
            try ctx.stderr.writeAll("jig session send: --data must not be null\n");
            return exit_usage;
        }
        break :blk .{ .text = try std.json.Stringify.valueAlloc(ctx.arena, value, .{}) };
    } else .{};
    const read_stdin = opts.stdin or (parsed.positional(1) == null and opts.data == null);
    const text = if (read_stdin)
        try ctx.stdin.allocRemaining(ctx.arena, .limited(4 << 20))
    else
        parsed.positional(1) orelse "";
    const has_text = std.mem.trim(u8, text, " \t\r\n").len > 0;
    if (!has_text and opts.data == null) {
        try ctx.stderr.writeAll("jig session send: empty prompt text\n");
        return exit_usage;
    }
    if (opts.visibility != null and !has_text) {
        try ctx.stderr.writeAll("jig session send: --visibility requires text\n");
        return exit_usage;
    }
    const post_text = if (has_text) text else "";
    const model_receives = !is_post or (post_text.len > 0 and opts.visibility != .user);
    if (!model_receives and (opts.no_run or opts.interrupt or opts.wait)) {
        try ctx.stderr.writeAll("jig session send: --no-run, --interrupt, and --wait require text for the model\n");
        return exit_usage;
    }

    const wait_timeout: ?u64 = if (opts.timeout) |t| t.ms else null;
    const rpc_timeout = wait_timeout orelse client.default_rpc_timeout_ms;
    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    var tracker: client.Tracker = undefined;
    if (opts.wait) {
        tracker = try .init(ctx.arena, opened.status, opened.agent_id);
        const sub = opened.conn.callTracking(
            ctx.gpa,
            .{ .subscribe = .{ .agent = opened.agent_id, .stream = false } },
            &tracker,
            rpc_timeout,
        ) catch |err| return reportCallError(ctx, opened.conn, "subscribe", err);
        owned.deinit(ctx.gpa, sub);
    }

    const delivery: ?protocol.PostDelivery = if (!model_receives)
        null
    else if (opts.interrupt)
        .interrupt
    else if (opts.no_run)
        .@"defer"
    else
        .queue;
    const method: protocol.Request.Method = if (is_post)
        .{ .post = .{
            .agents = &.{opened.agent_id},
            .name = opts.name orelse "",
            .text = post_text,
            .data = data_json,
            .visibility = opts.visibility,
            .delivery = delivery,
        } }
    else
        .{ .prompt_send = .{
            .agent = opened.agent_id,
            .text = text,
            .interrupt = opts.interrupt,
        } };
    const op_name: []const u8 = if (is_post) "post" else "prompt_send";
    const res = opened.conn.callTracking(
        ctx.gpa,
        method,
        if (opts.wait) &tracker else null,
        rpc_timeout,
    ) catch |err| return reportCallError(ctx, opened.conn, op_name, err);
    owned.deinit(ctx.gpa, res);

    if (!opts.wait) {
        if (opts.json) {
            try writeJsonLine(ctx.stdout, .{
                .id = opened.status.session.id,
                .agent = opened.agent_id,
                .submitted = true,
                .bytes = text.len,
            });
            return exit_ok;
        }
        try ctx.stdout.print("submitted to {s} ({d} bytes)\n", .{ opened.agent_id, text.len });
        return exit_ok;
    }

    const outcome = client.waitUntil(
        ctx.gpa,
        opened.conn,
        &tracker,
        opts.until,
        true,
        wait_timeout,
    ) catch |err| return reportCallError(ctx, opened.conn, "wait", err);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .id = opened.status.session.id,
            .agent = opened.agent_id,
            .submitted = true,
            .bytes = text.len,
            .reason = @tagName(outcome.reason),
            .reply = outcome.reply_text,
            .@"error" = outcome.last_error,
            .running_agents = outcome.running_agents,
            .running_jobs = outcome.running_jobs,
            .open_dialogs = outcome.open_dialogs,
        });
        return exit_ok;
    }
    if (outcome.reply_text.len > 0) {
        try ctx.stdout.writeAll(outcome.reply_text);
        if (!std.mem.endsWith(u8, outcome.reply_text, "\n")) try ctx.stdout.writeByte('\n');
    } else if (outcome.last_error) |msg| {
        try ctx.stdout.print("{s}: {s}\n", .{ @tagName(outcome.reason), msg });
    } else {
        try ctx.stdout.print("{s}\n", .{@tagName(outcome.reason)});
    }
    return exit_ok;
}

const TailOpts = struct {
    agent: ?[]const u8 = null,
    turns: u32 = 4,
    limit: u32 = 60,
    tools: bool = false,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .turns = .{ .value = "N", .help = "number of trailing turns to print (default: 4, 0 = all)" },
            .limit = .{ .value = "N", .help = "maximum journal records to replay (default: 60)" },
            .tools = .{ .help = "include tool calls and their output" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdTail(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        TailOpts,
        ctx,
        args,
        "jig session tail",
        "Replays recent conversation turns from the core.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const all_turns = client.replayTurns(
        ctx.gpa,
        ctx.arena,
        opened.conn,
        opened.agent_id,
        opts.limit,
        opts.tools,
        timeout_ms,
    ) catch |err| return reportCallError(ctx, opened.conn, "replay", err);

    const start_at = if (opts.turns == 0 or all_turns.len <= opts.turns) 0 else all_turns.len - opts.turns;
    const shown = all_turns[start_at..];

    const info = opened.conn.status(ctx.gpa, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "status", err);
    defer info.deinit(ctx.gpa);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .session = info,
            .agent = opened.agent_id,
            .turns = shown,
        });
        return exit_ok;
    }
    for (shown, 0..) |turn, i| {
        if (i > 0) try ctx.stdout.writeByte('\n');
        switch (turn.role) {
            .user => try ctx.stdout.writeAll("[user]\n"),
            .assistant => try ctx.stdout.writeAll("[assistant]\n"),
            .post => if (turn.name.len > 0) {
                try ctx.stdout.print("[post:{s}]\n", .{turn.name});
            } else if (turn.from.len > 0) {
                try ctx.stdout.print("[from {s}]\n", .{turn.from});
            } else if (turn.origin) |origin| {
                try ctx.stdout.print("[post:{t}]\n", .{origin});
            } else {
                try ctx.stdout.writeAll("[post]\n");
            },
        }
        if (turn.text.len > 0) {
            try ctx.stdout.writeAll(turn.text);
            if (!std.mem.endsWith(u8, turn.text, "\n")) try ctx.stdout.writeByte('\n');
        }
        for (turn.tools) |tool| {
            const mark = if (tool.is_error) "err" else "ok";
            try ctx.stdout.print("  tool {s} ({s}): {s}\n", .{ tool.name, mark, tool.summary });
            if (tool.output.len == 0) continue;
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, tool.output, "\n"), '\n');
            while (lines.next()) |line| try ctx.stdout.print("    {s}\n", .{line});
        }
    }
    return exit_ok;
}

const WaitOpts = struct {
    agent: ?[]const u8 = null,
    until: client.WaitCondition = .quiescent,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .until = .{ .value = "COND", .help = "quiescent (default), idle, dialog, failed, or any" },
            .timeout = .{ .value = "SEC", .help = "wait timeout in seconds (default: none)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdWait(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        WaitOpts,
        ctx,
        args,
        "jig session wait",
        "Blocks on live protocol events until COND is met (exit 124 on --timeout).\n" ++
            "`reply` holds assistant text received during the wait (empty if already settled).",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const wait_timeout: ?u64 = if (opts.timeout) |t| t.ms else null;
    const rpc_timeout = wait_timeout orelse client.default_rpc_timeout_ms;

    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    var tracker: client.Tracker = try .init(ctx.arena, opened.status, opened.agent_id);
    const sub = opened.conn.callTracking(
        ctx.gpa,
        .{ .subscribe = .{ .agent = opened.agent_id, .stream = false } },
        &tracker,
        rpc_timeout,
    ) catch |err|
        return reportCallError(ctx, opened.conn, "subscribe", err);
    owned.deinit(ctx.gpa, sub);

    const outcome = client.waitUntil(ctx.gpa, opened.conn, &tracker, opts.until, false, wait_timeout) catch |err|
        return reportCallError(ctx, opened.conn, "wait", err);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .target = outcome.target,
            .reason = @tagName(outcome.reason),
            .@"error" = outcome.last_error,
            .reply = outcome.reply_text,
            .running_agents = outcome.running_agents,
            .running_jobs = outcome.running_jobs,
            .open_dialogs = outcome.open_dialogs,
        });
        return exit_ok;
    }
    if (outcome.last_error) |msg| {
        try ctx.stdout.print("{s} ({s}): {s}\n", .{ @tagName(outcome.reason), outcome.target, msg });
    } else {
        try ctx.stdout.print("{s} ({s})\n", .{ @tagName(outcome.reason), outcome.target });
    }
    return exit_ok;
}

const EventsOpts = struct {
    agent: ?[]const u8 = null,
    timeout: ?cli.Seconds = null,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .timeout = .{ .value = "SEC", .help = "stop streaming after SEC seconds (exit 124)" },
        },
    };
};

fn cmdEvents(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        EventsOpts,
        ctx,
        args,
        "jig session events",
        "Streams live protocol frames for TARGET as NDJSON (one JSON line per message).",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const wait_timeout: ?u64 = if (opts.timeout) |t| t.ms else null;
    const rpc_timeout = wait_timeout orelse client.default_rpc_timeout_ms;

    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const sub = opened.conn.call(ctx.gpa, .{ .subscribe = .{ .agent = opened.agent_id } }, rpc_timeout) catch |err|
        return reportCallError(ctx, opened.conn, "subscribe", err);
    owned.deinit(ctx.gpa, sub);

    var timed_out: std.atomic.Value(bool) = .init(false);
    var timer: ?Io.Future(void) = if (wait_timeout) |ms|
        ctx.io.concurrent(runtime.hangUpAfter, .{ ctx.io, opened.conn.stream, ms, &timed_out }) catch null
    else
        null;
    defer if (timer) |*t| t.cancel(ctx.io);

    var line: Io.Writer.Allocating = .init(ctx.gpa);
    defer line.deinit();

    while (true) {
        const got = opened.conn.readLineWithFlag(&line, &timed_out) catch |err|
            return reportCallError(ctx, opened.conn, "events", err);
        if (!got) break;
        try ctx.stdout.writeAll(line.written());
        try ctx.stdout.writeByte('\n');
        try ctx.stdout.flush();
    }
    return exit_ok;
}

const InterruptOpts = struct {
    agent: ?[]const u8 = null,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdInterrupt(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        InterruptOpts,
        ctx,
        args,
        "jig session interrupt",
        "Interrupts the active turn of TARGET (idempotent when idle).",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const res = opened.conn.call(ctx.gpa, .{ .interrupt = opened.agent_id }, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "interrupt", err);
    owned.deinit(ctx.gpa, res);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{ .agent = opened.agent_id, .interrupted = true });
        return exit_ok;
    }
    try ctx.stdout.print("interrupted {s}\n", .{opened.agent_id});
    return exit_ok;
}

const TitleOpts = struct {
    agent: ?[]const u8 = null,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{
            .{ .name = "TARGET" },
            .{ .name = "TITLE" },
        },
        .flags = .{
            .agent = .{ .value = "AGENT", .help = "target agent: ID, /N, or N (default: root)" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdTitle(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        TitleOpts,
        ctx,
        args,
        "jig session title",
        "Sets the title of TARGET (pass \"\" to clear).",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const title = parsed.positional(1).?;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    var opened = switch (try AgentTarget.open(ctx, parsed.positional(0).?, opts.agent, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const res = opened.conn.call(ctx.gpa, .{ .agent_update = .{
        .agent = opened.agent_id,
        .title = title,
    } }, timeout_ms) catch |err| return reportCallError(ctx, opened.conn, "agent_update", err);
    owned.deinit(ctx.gpa, res);

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{ .agent = opened.agent_id, .title = title });
        return exit_ok;
    }
    try ctx.stdout.print("{s}: {s}\n", .{ opened.agent_id, title });
    return exit_ok;
}

const RestartOpts = struct {
    force: bool = false,
    cancel: bool = false,
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .force = .{ .help = "interrupt active work and restart immediately" },
            .cancel = .{ .help = "cancel a pending latched restart" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdRestart(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        RestartOpts,
        ctx,
        args,
        "jig session restart",
        "Reloads config/extensions in place or restarts the core binary on disk.\n" ++
            "Default mode reloads when unchanged or latches a graceful restart at the next safe point.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    if (opts.force and opts.cancel) {
        try ctx.stderr.writeAll("jig session restart: --force and --cancel are mutually exclusive\n");
        return exit_usage;
    }
    const mode: protocol.RestartRequest.Mode = if (opts.force) .force else if (opts.cancel) .cancel else .auto;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    var opened = switch (try ConnectedTarget.open(ctx, parsed.positional(0).?)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit();

    const res = opened.conn.call(ctx.gpa, .{ .restart = .{ .mode = mode } }, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "restart", err);
    defer owned.deinit(ctx.gpa, res);

    const restart = switch (res) {
        .restart => |r| r,
        else => {
            try ctx.stderr.writeAll("jig session restart: unexpected response\n");
            return exit_err;
        },
    };
    const reason = if (restart == .pending) restart.pending else "";
    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{
            .id = opened.id,
            .outcome = @tagName(restart),
            .reason = reason,
        });
        return exit_ok;
    }
    if (reason.len > 0) {
        try ctx.stdout.print("{s}: {s} ({s})\n", .{
            opened.id,
            @tagName(restart),
            reason,
        });
    } else {
        try ctx.stdout.print("{s}: {s}\n", .{ opened.id, @tagName(restart) });
    }
    return exit_ok;
}

const StopOpts = struct {
    timeout: ?cli.Seconds = null,
    json: bool = false,

    pub const cli_spec = .{
        .positionals = &.{.{ .name = "TARGET" }},
        .flags = .{
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
            .json = .{ .help = "output JSON object" },
        },
    };
};

fn cmdStop(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        StopOpts,
        ctx,
        args,
        "jig session stop",
        "Stops a running core cleanly and waits until it exits.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    var opened = switch (try ConnectedTarget.open(ctx, parsed.positional(0).?)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit();

    const res = opened.conn.call(ctx.gpa, .stop, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "stop", err);
    owned.deinit(ctx.gpa, res);
    if (!try runtime.waitForExit(ctx.io, opened.socket, timeout_ms)) {
        try ctx.stderr.print("jig session: stop: {s} is still exiting\n", .{opened.id});
        return exit_timeout;
    }

    if (opts.json) {
        try writeJsonLine(ctx.stdout, .{ .id = opened.id, .stopped = true });
        return exit_ok;
    }
    try ctx.stdout.print("stopped {s}\n", .{opened.id});
    return exit_ok;
}

const RpcOpts = struct {
    attach: bool = false,
    timeout: ?cli.Seconds = null,

    pub const cli_spec = .{
        .positionals = &.{
            .{ .name = "TARGET" },
            .{ .name = "METHOD" },
            .{ .name = "PARAMS_JSON", .required = false },
        },
        .flags = .{
            .attach = .{ .help = "send an `attach` handshake before calling METHOD" },
            .timeout = .{ .value = "SEC", .help = "RPC timeout in seconds (default: 10)" },
        },
    };
};

fn cmdRpc(ctx: *Context, args: []const []const u8) !u8 {
    const parsed = switch (try parseSubcommand(
        RpcOpts,
        ctx,
        args,
        "jig session rpc",
        "Sends one raw JSON-RPC request and prints the raw JSON response line.",
    )) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    const opts = parsed.options;
    const timeout_ms = if (opts.timeout) |t| t.ms else client.default_rpc_timeout_ms;

    const resolved = (try resolveTarget(ctx, parsed.positional(0).?)) orelse return exit_err;
    const conn = (try connectTarget(ctx, resolved.socket)) orelse return exit_err;
    defer conn.close();

    if (opts.attach) {
        const attached = conn.attach(ctx.gpa, "jig-session", timeout_ms) catch |err|
            return reportCallError(ctx, conn, "attach", err);
        attached.deinit(ctx.gpa);
    }

    const line = conn.callRaw(ctx.arena, parsed.positional(1).?, parsed.positional(2), timeout_ms) catch |err|
        return reportCallError(ctx, conn, "rpc", err);
    try ctx.stdout.writeAll(line);
    try ctx.stdout.writeByte('\n');
    return exit_ok;
}

const testing = std.testing;

const TestRun = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn runInMemory(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    exe_override: ?[]const u8,
    stdin_text: []const u8,
    args: []const []const u8,
) !TestRun {
    var stdin_reader: Io.Reader = .fixed(stdin_text);
    var out_alloc: Io.Writer.Allocating = .init(arena);
    var err_alloc: Io.Writer.Allocating = .init(arena);
    var ctx: Context = .{
        .gpa = testing.allocator,
        .arena = arena,
        .io = io,
        .env = env,
        .cwd = cwd,
        .stdin = &stdin_reader,
        .stdout = &out_alloc.writer,
        .stderr = &err_alloc.writer,
        .exe_override = exe_override,
    };
    const code = try run(&ctx, args);
    return .{
        .code = code,
        .stdout = out_alloc.written(),
        .stderr = err_alloc.written(),
    };
}

test "jig session help and invalid usage return expected exit codes" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);

    const no_args = try runInMemory(arena, io, &env, ".", null, "", &.{});
    try testing.expectEqual(exit_usage, no_args.code);
    try testing.expect(std.mem.find(u8, no_args.stderr, "jig session ls") != null);

    const help = try runInMemory(arena, io, &env, ".", null, "", &.{"--help"});
    try testing.expectEqual(exit_ok, help.code);
    try testing.expect(std.mem.find(u8, help.stdout, "jig session wait") != null);

    const tail_help = try runInMemory(arena, io, &env, ".", null, "", &.{ "tail", "--help" });
    try testing.expectEqual(exit_ok, tail_help.code);
    try testing.expect(std.mem.find(u8, tail_help.stdout, "--turns N") != null);
    try testing.expect(std.mem.find(u8, tail_help.stdout, "jig session stop") == null);

    const inspect_help = try runInMemory(arena, io, &env, ".", null, "", &.{ "inspect", "--help" });
    try testing.expectEqual(exit_ok, inspect_help.code);
    try testing.expect(std.mem.find(u8, inspect_help.stdout, "--full") != null);

    const bad = try runInMemory(arena, io, &env, ".", null, "", &.{"nope"});
    try testing.expectEqual(exit_usage, bad.code);

    const empty_send = try runInMemory(arena, io, &env, ".", null, "   \n", &.{ "send", "abc", "--stdin" });
    try testing.expectEqual(exit_usage, empty_send.code);

    const bad_restart = try runInMemory(arena, io, &env, ".", null, "", &.{ "restart", "abc", "--force", "--cancel" });
    try testing.expectEqual(exit_usage, bad_restart.code);

    const bad_no_run = try runInMemory(arena, io, &env, ".", null, "", &.{ "send", "abc", "hi", "--no-run" });
    try testing.expectEqual(exit_usage, bad_no_run.code);

    const bad_no_run_wait = try runInMemory(arena, io, &env, ".", null, "", &.{
        "send", "abc", "hi", "--name", "ci.build", "--no-run", "--wait",
    });
    try testing.expectEqual(exit_usage, bad_no_run_wait.code);

    const bad_no_run_interrupt = try runInMemory(arena, io, &env, ".", null, "", &.{
        "send", "abc", "hi", "--name", "ci.build", "--no-run", "--interrupt",
    });
    try testing.expectEqual(exit_usage, bad_no_run_interrupt.code);

    const bad_vis_data = try runInMemory(arena, io, &env, ".", null, "", &.{
        "send", "abc", "--data", "{\"n\":1}", "--visibility", "agent",
    });
    try testing.expectEqual(exit_usage, bad_vis_data.code);

    const bad_json_data = try runInMemory(arena, io, &env, ".", null, "", &.{
        "send", "abc", "--data", "{not-json}",
    });
    try testing.expectEqual(exit_usage, bad_json_data.code);

    for ([_][]const u8{ "ci", "jig.build", "CI.build" }) |name| {
        const bad_name = try runInMemory(arena, io, &env, ".", null, "", &.{ "send", "abc", "hi", "--name", name });
        try testing.expectEqual(exit_usage, bad_name.code);
    }
}

test "jig session controls a fake-model core end to end and attaches no UI" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const jig_exe = try helpers.builtJig(arena, io);
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    const home = try Io.Dir.path.join(arena, &.{ tmp.path(), "home" });
    const run_tmp = try Io.Dir.path.join(arena, &.{ tmp.path(), "tmp" });
    const work = try Io.Dir.path.join(arena, &.{ tmp.path(), "work" });
    for ([_][]const u8{ home, run_tmp, work }) |dir| try Io.Dir.cwd().createDirPath(io, dir);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", try Io.Dir.path.join(arena, &.{ home, ".config" }));
    try env.put("XDG_STATE_HOME", try Io.Dir.path.join(arena, &.{ home, ".local", "state" }));
    try env.put("XDG_DATA_HOME", try Io.Dir.path.join(arena, &.{ home, ".local", "share" }));
    try env.put("XDG_CACHE_HOME", try Io.Dir.path.join(arena, &.{ home, ".cache" }));
    try env.put("XDG_RUNTIME_DIR", run_tmp);
    try env.put("TMPDIR", run_tmp);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    const refused = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "start", "--cwd", work, "--model=nosuch", "--no-init",
    });
    try testing.expectEqual(exit_err, refused.code);
    try testing.expectStringStartsWith(
        refused.stderr,
        "jig session start: the core did not start: unknown model nosuch; known models: ",
    );

    const config_dir = try Io.Dir.path.join(arena, &.{ home, ".config", "jig" });
    try Io.Dir.cwd().createDirPath(io, config_dir);
    const uis_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "uis" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try Io.Dir.path.join(arena, &.{ config_dir, "init.lua" }),
        .data = try arena.print(
            \\from_init = true
            \\jig.on("turn_start", function()
            \\  assert(jig.fs.write("{s}", tostring(#jig.ui.list())))
            \\end)
        , .{uis_path}),
    });

    const script_path = try Io.Dir.path.join(arena, &.{ work, "session.lua" });
    const broken = [_]struct { source: []const u8, reason: []const u8 }{
        .{ .source = "jig.agents.default = {", .reason = "session.lua:1: " },
        .{ .source = "\nerror('stop here')", .reason = "session.lua:2: stop here" },
        .{ .source = "jig.agents.default.limits = { step = 5 }", .reason = "unknown field step" },
    };
    for (broken) |case| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = case.source });
        const failed = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "start", "--lua", "session.lua" });
        try testing.expectEqual(exit_err, failed.code);
        try testing.expectStringStartsWith(failed.stderr, "jig session start: the core did not start: ");
        try testing.expect(std.mem.find(u8, failed.stderr, case.reason) != null);
    }
    const missing = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "start", "--lua", "missing.lua" });
    try testing.expectEqual(exit_err, missing.code);
    try testing.expect(std.mem.find(u8, missing.stderr, "missing.lua") != null);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data =
        \\assert(from_init)
        \\jig.agents.default.model = "fake"
        \\jig.notify("careful", "error")
    });
    const started = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "start", "--cwd", work, "-l", "session.lua", "--log-dir", "logs", "--title", "demo-session", "--json",
    });
    try testing.expectEqual(exit_ok, started.code);
    const StartOut = struct { id: []const u8, title: []const u8, socket: []const u8, pid: u32 };
    const st = try std.json.parseFromSliceLeaky(
        StartOut,
        arena,
        started.stdout,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expect(st.id.len > 0);
    try testing.expectEqualStrings("demo-session", st.title);
    const log = try arena.print("{s}/logs/{s}.log", .{ work, st.id });
    try Io.Dir.cwd().access(io, log, .{});
    defer {
        _ = runInMemory(arena, io, &env, work, jig_exe, "", &.{ "stop", st.id }) catch {};
    }

    const ls_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "ls", "--json" });
    try testing.expectEqual(exit_ok, ls_res.code);
    try testing.expect(std.mem.find(u8, ls_res.stdout, st.id) != null);

    const status_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "status", st.id, "--json" });
    try testing.expectEqual(exit_ok, status_res.code);
    try testing.expect(std.mem.find(u8, status_res.stdout, "\"demo-session\"") != null);

    const title_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "title", st.id, "renamed-session", "--json",
    });
    try testing.expectEqual(exit_ok, title_res.code);
    try testing.expect(std.mem.find(u8, title_res.stdout, "\"renamed-session\"") != null);

    const send_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "send", st.id, "hello from cli", "--wait", "--timeout=10", "--json",
    });
    try testing.expectEqual(exit_ok, send_res.code);
    const SendOut = struct { submitted: bool, reason: []const u8, reply: []const u8 };
    const sent = try std.json.parseFromSliceLeaky(
        SendOut,
        arena,
        send_res.stdout,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expect(sent.submitted);
    try testing.expectEqualStrings("quiescent", sent.reason);
    try testing.expect(sent.reply.len > 0);
    try testing.expectEqualStrings("0", try Io.Dir.cwd().readFileAlloc(io, uis_path, arena, .limited(16)));

    const tail_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "tail", st.id, "--turns=4", "--json" });
    try testing.expectEqual(exit_ok, tail_res.code);
    try testing.expect(std.mem.find(u8, tail_res.stdout, "hello from cli") != null);

    const tool_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "send", st.id, "$ printf 'one\\ntwo\\n'", "--wait", "--timeout=10",
    });
    try testing.expectEqual(exit_ok, tool_res.code);
    const tools_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "tail", st.id, "--tools" });
    try testing.expectEqual(exit_ok, tools_res.code);
    try testing.expect(std.mem.find(u8, tools_res.stdout, "\n    one\n    two\n") != null);

    const wait_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "wait", st.id, "--until=quiescent", "--timeout", "5", "--json",
    });
    try testing.expectEqual(exit_ok, wait_res.code);
    try testing.expect(std.mem.find(u8, wait_res.stdout, "\"quiescent\"") != null);

    const inspect_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "inspect", st.id, "--json" });
    try testing.expectEqual(exit_ok, inspect_res.code);
    try testing.expect(std.mem.find(u8, inspect_res.stdout, "\"renamed-session\"") != null);
    try testing.expect(std.mem.find(u8, inspect_res.stdout, "\"models\"") == null);
    try testing.expect(std.mem.find(u8, inspect_res.stdout, "\"usage\":") != null);

    const inspect_full = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "inspect", st.id, "--full", "--json",
    });
    try testing.expectEqual(exit_ok, inspect_full.code);
    try testing.expect(std.mem.find(u8, inspect_full.stdout, "\"models\"") != null);
    try testing.expect(std.mem.find(u8, inspect_full.stdout, "\"usage\":") != null);

    const rpc_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "rpc", st.id, "status" });
    try testing.expectEqual(exit_ok, rpc_res.code);
    try testing.expect(std.mem.find(u8, rpc_res.stdout, st.id) != null);

    const int_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "interrupt", st.id, "--json" });
    try testing.expectEqual(exit_ok, int_res.code);

    const restart_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "restart", st.id, "--cancel", "--json",
    });
    try testing.expectEqual(exit_ok, restart_res.code);
    try testing.expect(std.mem.find(u8, restart_res.stdout, "\"cancelled\"") != null);

    const stdin_res = try runInMemory(arena, io, &env, work, jig_exe, "from stdin\n", &.{
        "send", st.id, "--stdin", "--wait", "--timeout", "10",
    });
    try testing.expectEqual(exit_ok, stdin_res.code);
    try testing.expect(stdin_res.stdout.len > 0);

    const event_quiet = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "send", st.id, "quiet post body", "--name", "ci.build", "--no-run", "--json",
    });
    try testing.expectEqual(exit_ok, event_quiet.code);
    try testing.expect(std.mem.find(u8, event_quiet.stdout, "\"submitted\":true") != null);
    const after_quiet = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "status", st.id });
    try testing.expectEqual(exit_ok, after_quiet.code);
    try testing.expect(std.mem.find(u8, after_quiet.stdout, "state:    idle") != null);

    const event_wake = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "send", st.id, "wake post body", "--name", "ci.build", "--wait", "--timeout", "10", "--json",
    });
    try testing.expectEqual(exit_ok, event_wake.code);
    try testing.expect(std.mem.find(u8, event_wake.stdout, "\"quiescent\"") != null);
    const events_tail = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "tail", st.id, "--turns=3", "--json" });
    try testing.expectEqual(exit_ok, events_tail.code);
    try testing.expect(std.mem.find(u8, events_tail.stdout, "wake post body") != null);
    var sess_dir = try session_dirs.openDir(io, try session_dirs.root(arena, &env), work);
    defer sess_dir.close(io);
    const journal_name = try arena.print("{s}.jsonl", .{st.id});
    const journal_text = try sess_dir.readFileAlloc(io, journal_name, arena, .limited(1 << 20));
    const quiet_at = std.mem.find(u8, journal_text, "quiet post body").?;
    const wake_at = std.mem.find(u8, journal_text, "wake post body").?;
    try testing.expect(quiet_at < wake_at);
    try testing.expect(std.mem.find(u8, journal_text[quiet_at..wake_at], "\"type\":\"assistant\"") == null);

    const events_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "events", st.id, "--timeout", "0.05",
    });
    try testing.expectEqual(exit_timeout, events_res.code);

    const status_human = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "status", st.id });
    try testing.expectEqual(exit_ok, status_human.code);
    try testing.expect(std.mem.find(u8, status_human.stdout, "renamed-session") != null);

    const unix_target = try arena.print("unix://{s}", .{st.socket});
    const restart_unix = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "restart", unix_target, "--cancel", "--json",
    });
    try testing.expectEqual(exit_ok, restart_unix.code);
    try testing.expect(std.mem.find(u8, restart_unix.stdout, st.socket) != null);

    const stop_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "stop", unix_target, "--json" });
    try testing.expectEqual(exit_ok, stop_res.code);
    try testing.expect(std.mem.find(u8, stop_res.stdout, "\"stopped\":true") != null);
    try testing.expect(std.mem.find(u8, stop_res.stdout, st.socket) != null);
    try testing.expectEqual(null, runtime.readPid(io, Io.Dir.path.dirname(st.socket).?));

    const all_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "ls", "--all", "--limit", "1", "--json",
    });
    try testing.expectEqual(exit_ok, all_res.code);
    try testing.expect(std.mem.find(u8, all_res.stdout, st.id) != null);

    const all_human = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "ls", "--all", "--limit", "1" });
    try testing.expectEqual(exit_ok, all_human.code);
    try testing.expect(std.mem.find(u8, all_human.stdout, "\tsaved\t-\t") != null);
}

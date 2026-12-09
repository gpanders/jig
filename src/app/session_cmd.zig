//! Command-line interface for `jig session <subcommand>`.
//! Talks to live jig cores through `client.zig` without importing the TUI.

const std = @import("std");

const client = @import("client.zig");
const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const session_list = @import("../session/list.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const exit_ok: u8 = 0;
pub const exit_err: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_timeout: u8 = 124;

pub const usage =
    \\Usage:
    \\  jig session ls [--all] [--cwd DIR] [--limit N] [--json]
    \\  jig session start [--cwd DIR] [--session ID] [--title T] [--model M]
    \\                    [--thinking L] [--no-init] [--no-session] [--log-file PATH]
    \\                    [--timeout SEC] [--json]
    \\  jig session status TARGET [--timeout SEC] [--json]
    \\  jig session inspect TARGET [--agent N] [--full] [--timeout SEC] [--json]
    \\  jig session send TARGET [TEXT] [--stdin] [--agent N] [--interrupt]
    \\                   [--wait] [--until COND] [--timeout SEC] [--json]
    \\  jig session tail TARGET [--agent N] [--turns N] [--limit N] [--tools]
    \\                   [--timeout SEC] [--json]
    \\  jig session wait TARGET [--agent N] [--until COND] [--timeout SEC] [--json]
    \\  jig session events TARGET [--agent N] [--timeout SEC]
    \\  jig session interrupt TARGET [--agent N] [--timeout SEC] [--json]
    \\  jig session title TARGET TITLE [--agent N] [--timeout SEC] [--json]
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

fn subcommandUsage(sub: Subcommand) []const u8 {
    return switch (sub) {
        .ls =>
        \\Usage: jig session ls [--all] [--cwd DIR] [--limit N] [--json]
        \\
        \\Lists live cores (and saved sessions on disk with --all).
        \\State values: idle, running, waiting (dialog open), failed, saved.
        \\
        \\Options:
        \\  -a, --all      include saved sessions from disk
        \\  --cwd DIR      filter to sessions in DIR
        \\  --limit N      show at most N sessions (0 = unlimited)
        \\  --json         output JSON array
        \\
        ,
        .start =>
        \\Usage: jig session start [options]
        \\
        \\Starts a detached `jig serve` core and waits until its socket accepts connections.
        \\
        \\Options:
        \\  --cwd DIR          working directory for the core (default: current directory)
        \\  --session ID       resume saved session ID
        \\  --title TEXT       set session title after startup
        \\  --model NAME       starting model
        \\  --thinking LEVEL   off, low, medium, high, or max
        \\  --no-init          skip init.lua
        \\  --no-session       do not write a session journal to disk
        \\  --log-file PATH    write core stderr to PATH
        \\  --timeout SEC      startup timeout in seconds (default: 15)
        \\  --json             output JSON object
        \\
        ,
        .status =>
        \\Usage: jig session status TARGET [--timeout SEC] [--json]
        \\
        \\Queries one core via the unattached `status` RPC.
        \\State values: idle, running, waiting (dialog open), failed.
        \\
        \\Options:
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .inspect =>
        \\Usage: jig session inspect TARGET [--agent N] [--full] [--timeout SEC] [--json]
        \\
        \\Returns session details, agents, jobs, and open dialogs.
        \\Default --json omits the full model catalog and completed job result bodies.
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --full         include full model catalog and job result bodies in --json
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .send =>
        \\Usage: jig session send TARGET [TEXT] [--stdin] [--agent N] [--interrupt]
        \\                        [--wait] [--until COND] [--timeout SEC] [--json]
        \\
        \\Submits a prompt to TARGET. Reads stdin when --stdin is set or TEXT is omitted.
        \\
        \\Options:
        \\  --stdin        read prompt text from standard input
        \\  --agent N      target agent number (default: 0 / root)
        \\  --interrupt    steer an active run immediately instead of queueing
        \\  --wait         block until the run finishes (default --until: any)
        \\  --until COND   quiescent, idle, dialog, failed, or any
        \\  --timeout SEC  timeout in seconds (default: 10 without --wait; none with --wait)
        \\  --json         output JSON object
        \\
        ,
        .tail =>
        \\Usage: jig session tail TARGET [--agent N] [--turns N] [--limit N] [--tools]
        \\                        [--timeout SEC] [--json]
        \\
        \\Replays recent conversation turns from the core.
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --turns N      number of trailing turns to print (default: 4, 0 = all replayed)
        \\  --limit N      maximum journal records to replay (default: 60)
        \\  --tools        include tool calls and result summaries
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .wait =>
        \\Usage: jig session wait TARGET [--agent N] [--until COND] [--timeout SEC] [--json]
        \\
        \\Blocks on live protocol events until COND is met (exit 124 on --timeout).
        \\`reply` holds assistant text streamed during the wait (empty if already settled).
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --until COND   quiescent (default), idle, dialog, failed, or any
        \\  --timeout SEC  wait timeout in seconds (default: none)
        \\  --json         output JSON object
        \\
        ,
        .events =>
        \\Usage: jig session events TARGET [--agent N] [--timeout SEC]
        \\
        \\Streams live protocol frames for TARGET as NDJSON (one JSON line per message).
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --timeout SEC  stop streaming after SEC seconds (exit 124)
        \\
        ,
        .interrupt =>
        \\Usage: jig session interrupt TARGET [--agent N] [--timeout SEC] [--json]
        \\
        \\Interrupts the active run of TARGET (idempotent when idle).
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .title =>
        \\Usage: jig session title TARGET TITLE [--agent N] [--timeout SEC] [--json]
        \\
        \\Sets the title of TARGET (pass "" to clear).
        \\
        \\Options:
        \\  --agent N      target agent number (default: 0 / root)
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .restart =>
        \\Usage: jig session restart TARGET [--force|--cancel] [--timeout SEC] [--json]
        \\
        \\Reloads config/extensions in place or restarts the core binary on disk.
        \\Default mode reloads when unchanged or latches a graceful restart at the next safe point.
        \\
        \\Options:
        \\  --force        interrupt active work and restart immediately
        \\  --cancel       cancel a pending latched restart
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .stop =>
        \\Usage: jig session stop TARGET [--timeout SEC] [--json]
        \\
        \\Stops a running core cleanly.
        \\
        \\Options:
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\  --json         output JSON object
        \\
        ,
        .rpc =>
        \\Usage: jig session rpc TARGET METHOD [PARAMS_JSON] [--attach] [--timeout SEC]
        \\
        \\Sends one raw JSON-RPC request and prints the raw JSON response line.
        \\
        \\Options:
        \\  --attach       send an `attach` handshake before calling METHOD
        \\  --timeout SEC  RPC timeout in seconds (default: 10)
        \\
        ,
    };
}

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
    // ziglint-ignore: Z026
    defer stdout.interface.flush() catch {};
    var err_buf: [2048]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
    // ziglint-ignore: Z026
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
    if (isHelp(args[0])) {
        try ctx.stdout.writeAll(usage);
        return exit_ok;
    }
    const sub = std.meta.stringToEnum(Subcommand, args[0]) orelse {
        try ctx.stderr.print("jig session: unknown subcommand '{s}' (see jig session --help)\n", .{args[0]});
        return exit_usage;
    };
    const rest = args[1..];
    for (rest) |arg| {
        if (isHelp(arg)) {
            try ctx.stdout.writeAll(subcommandUsage(sub));
            return exit_ok;
        }
    }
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

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn parseSecondsMs(raw: []const u8) error{InvalidNumber}!u64 {
    const secs = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber;
    if (!std.math.isFinite(secs) or secs <= 0) return error.InvalidNumber;
    const ms = secs * 1000.0;
    if (ms >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) return std.math.maxInt(u64);
    return @max(@as(u64, 1), @as(u64, @intFromFloat(@ceil(ms))));
}

fn parseU32(raw: []const u8) error{InvalidNumber}!u32 {
    return std.fmt.parseInt(u32, raw, 10) catch return error.InvalidNumber;
}

fn nextValue(args: []const []const u8, index: *usize) error{MissingValue}![]const u8 {
    if (index.* + 1 >= args.len) return error.MissingValue;
    index.* += 1;
    return args[index.*];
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

const AttachedTarget = struct {
    socket: []const u8,
    conn: *client.Conn,
    attached: protocol.Attached,
    agent_id: []const u8,

    const OpenResult = union(enum) {
        ok: AttachedTarget,
        exit: u8,
    };

    fn open(ctx: *Context, raw: []const u8, agent_flag: ?u32, timeout_ms: u64) !OpenResult {
        const resolved = (try resolveTarget(ctx, raw)) orelse return .{ .exit = exit_err };
        const conn = (try connectTarget(ctx, resolved.socket)) orelse return .{ .exit = exit_err };
        errdefer conn.close();

        const attached = conn.attach(ctx.gpa, "jig-session", timeout_ms) catch |err| {
            const code = try reportCallError(ctx, conn, "attach", err);
            conn.close();
            return .{ .exit = code };
        };
        errdefer attached.deinit(ctx.gpa);

        const agent_id = try client.agentIdFor(
            ctx.arena,
            attached.session.id,
            client.effectiveAgentNum(agent_flag, resolved.agent_num),
        );
        return .{ .ok = .{
            .socket = resolved.socket,
            .conn = conn,
            .attached = attached,
            .agent_id = agent_id,
        } };
    }

    fn deinit(self: *AttachedTarget, gpa: Allocator) void {
        self.attached.deinit(gpa);
        self.conn.close();
        self.* = undefined;
    }
};

const BasicArgs = struct {
    target: []const u8,
    agent_num: ?u32 = null,
    timeout_ms: ?u64 = null,
    json_out: bool = false,
};

fn parseBasicArgs(
    ctx: *Context,
    sub: []const u8,
    args: []const []const u8,
    allow_agent: bool,
    allow_json: bool,
) !?BasicArgs {
    var target: ?[]const u8 = null;
    var out: BasicArgs = .{ .target = "" };
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (allow_json and std.mem.eql(u8, arg, "--json")) {
            out.json_out = true;
        } else if (allow_agent and std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch {
                _ = try missingArg(ctx, sub, arg);
                return null;
            };
            out.agent_num = parseU32(raw) catch {
                _ = try badNumber(ctx, sub, arg, raw);
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch {
                _ = try missingArg(ctx, sub, arg);
                return null;
            };
            out.timeout_ms = parseSecondsMs(raw) catch {
                _ = try badNumber(ctx, sub, arg, raw);
                return null;
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session {s}: unknown flag '{s}'\n", .{ sub, arg });
            return null;
        } else if (target == null) {
            target = arg;
        } else {
            try ctx.stderr.print("jig session {s}: unexpected argument '{s}'\n", .{ sub, arg });
            return null;
        }
    }
    out.target = target orelse {
        try ctx.stderr.print("jig session {s}: missing TARGET\n", .{sub});
        return null;
    };
    return out;
}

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
    var show_all = false;
    var json_out = false;
    var cwd_filter: ?[]const u8 = null;
    var limit: u32 = 0;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            show_all = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--cwd")) {
            cwd_filter = nextValue(args, &idx) catch {
                try ctx.stderr.writeAll("jig session ls: --cwd requires a path\n");
                return exit_usage;
            };
        } else if (std.mem.eql(u8, arg, "--limit")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "ls", arg);
            limit = parseU32(raw) catch return badNumber(ctx, "ls", arg, raw);
        } else {
            try ctx.stderr.print("jig session ls: unknown argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }

    const parent = runtime.runtimeParent(ctx.arena, ctx.io, ctx.env) catch |err| {
        try ctx.stderr.print("jig session ls: cannot determine runtime directory: {t}\n", .{err});
        return exit_err;
    };
    const all_rows = collectLsRows(ctx, parent, show_all, cwd_filter) catch |err| switch (err) {
        error.InsecureRuntimeDir => {
            try ctx.stderr.print("jig session ls: runtime directory '{s}' is not private to this user\n", .{parent});
            return exit_err;
        },
        else => return err,
    };
    const rows = if (limit > 0 and all_rows.len > limit) all_rows[0..limit] else all_rows;

    if (json_out) {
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
            try ctx.stdout.print("{s}\t{s}\t-\t{s}\t{s}\n", .{
                row.id,
                row.state,
                label,
                row.cwd,
            });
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

    std.mem.sort(LsRow, rows.items, {}, lsRowOrder);
    return rows.items;
}

fn lsRowOrder(_: void, a: LsRow, b: LsRow) bool {
    if (a.live != b.live) return a.live;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

fn cmdStart(ctx: *Context, args: []const []const u8) !u8 {
    var opts: client.StartOptions = .{
        .cwd = ctx.cwd,
        .exe = ctx.exe_override,
    };
    var json_out = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--cwd")) {
            opts.cwd = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
        } else if (std.mem.eql(u8, arg, "--session")) {
            opts.session_id = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
        } else if (std.mem.eql(u8, arg, "--title")) {
            opts.title = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
        } else if (std.mem.eql(u8, arg, "--model")) {
            opts.model = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
        } else if (std.mem.eql(u8, arg, "--thinking")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
            opts.thinking = std.meta.stringToEnum(protocol.Level, raw) orelse {
                try ctx.stderr.print("jig session start: invalid thinking level '{s}'\n", .{raw});
                return exit_usage;
            };
        } else if (std.mem.eql(u8, arg, "--no-init")) {
            opts.no_init = true;
        } else if (std.mem.eql(u8, arg, "--no-session")) {
            opts.no_session = true;
        } else if (std.mem.eql(u8, arg, "--log-file")) {
            opts.log_file = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "start", arg);
            opts.timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "start", arg, raw);
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else {
            try ctx.stderr.print("jig session start: unknown argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }

    const started = client.startDetached(ctx.gpa, ctx.arena, ctx.io, ctx.env, opts) catch |err| switch (err) {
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

    if (json_out) {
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

fn cmdStatus(ctx: *Context, args: []const []const u8) !u8 {
    const opts = (try parseBasicArgs(ctx, "status", args, false, true)) orelse return exit_usage;
    const timeout_ms = opts.timeout_ms orelse client.default_rpc_timeout_ms;
    const resolved = (try resolveTarget(ctx, opts.target)) orelse return exit_err;
    const conn = (try connectTarget(ctx, resolved.socket)) orelse return exit_err;
    defer conn.close();

    const info = conn.status(ctx.gpa, timeout_ms) catch |err| return reportCallError(ctx, conn, "status", err);
    defer info.deinit(ctx.gpa);

    if (opts.json_out) {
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

const CompactJob = struct {
    id: []const u8,
    agent: []const u8,
    call: []const u8,
    tool: []const u8,
    summary: []const u8,
    progress: []const u8,
    started_ms: i64,
    status: ?protocol.Job.Status,
    code: ?u32,
    ended_ms: ?i64,
};

fn cmdInspect(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var agent_flag: ?u32 = null;
    var timeout_ms: u64 = client.default_rpc_timeout_ms;
    var json_out = false;
    var full = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--full")) {
            full = true;
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "inspect", arg);
            agent_flag = parseU32(raw) catch return badNumber(ctx, "inspect", arg, raw);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "inspect", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "inspect", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session inspect: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else {
            try ctx.stderr.print("jig session inspect: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session inspect: missing TARGET\n");
        return exit_usage;
    };
    var opened = switch (try AttachedTarget.open(ctx, raw, agent_flag, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const details = opened.conn.sessionInfo(ctx.gpa, opened.agent_id, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "session_info", err);
    defer details.deinit(ctx.gpa);

    if (json_out) {
        if (full) {
            try writeJsonLine(ctx.stdout, .{
                .socket = opened.socket,
                .session = opened.attached.session,
                .details = details,
                .agents = opened.attached.agents,
                .jobs = opened.attached.jobs,
                .dialogs = opened.attached.dialogs,
            });
            return exit_ok;
        }
        const compact_jobs = try ctx.arena.alloc(CompactJob, opened.attached.jobs.len);
        for (opened.attached.jobs, compact_jobs) |job, *dst| {
            dst.* = .{
                .id = job.id,
                .agent = job.agent,
                .call = job.call,
                .tool = job.tool,
                .summary = job.summary,
                .progress = job.progress,
                .started_ms = job.started_ms,
                .status = job.status,
                .code = job.code,
                .ended_ms = job.ended_ms,
            };
        }
        try writeJsonLine(ctx.stdout, .{
            .socket = opened.socket,
            .session = .{
                .id = opened.attached.session.id,
                .cwd = opened.attached.session.cwd,
                .model = opened.attached.session.model,
                .level = opened.attached.session.level,
            },
            .details = details,
            .agents = opened.attached.agents,
            .jobs = compact_jobs,
            .dialogs = opened.attached.dialogs,
        });
        return exit_ok;
    }
    try ctx.stdout.print("session:  {s} (pid {d})\nagent:    {s}\nmodel:    {s}\ncwd:      {s}\n", .{
        details.id,
        details.pid,
        details.agent,
        details.model,
        details.cwd,
    });
    try ctx.stdout.print("agents:   {d} total, {d} active\njobs:     {d} running, {d} total\ndialogs:  {d}\n", .{
        details.agents,
        details.active_agents,
        details.running_jobs,
        details.total_jobs,
        opened.attached.dialogs.len,
    });
    for (opened.attached.agents) |snap| {
        const state_str = if (snap.state.started_ms != null) "running" else "idle";
        try ctx.stdout.print("  agent {s} [{s}] {s}\n", .{ snap.agent.id, state_str, snap.agent.title });
    }
    for (opened.attached.jobs) |job| {
        const st = if (job.status) |s| @tagName(s) else "running";
        try ctx.stdout.print("  job   {s} [{s}] {s}: {s}\n", .{ job.id, st, job.tool, job.summary });
    }
    return exit_ok;
}

const SendArgs = struct {
    target: []const u8,
    text: ?[]const u8 = null,
    read_stdin: bool = false,
    agent_num: ?u32 = null,
    interrupt: bool = false,
    wait: bool = false,
    until: client.WaitCondition = .any,
    timeout_ms: ?u64 = null,
    json_out: bool = false,
};

fn parseSendArgs(ctx: *Context, args: []const []const u8) !?SendArgs {
    var target: ?[]const u8 = null;
    var parsed: SendArgs = .{ .target = "" };
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--stdin")) {
            parsed.read_stdin = true;
        } else if (std.mem.eql(u8, arg, "--interrupt")) {
            parsed.interrupt = true;
        } else if (std.mem.eql(u8, arg, "--wait")) {
            parsed.wait = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            parsed.json_out = true;
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch {
                _ = try missingArg(ctx, "send", arg);
                return null;
            };
            parsed.agent_num = parseU32(raw) catch {
                _ = try badNumber(ctx, "send", arg, raw);
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--until")) {
            const raw = nextValue(args, &idx) catch {
                _ = try missingArg(ctx, "send", arg);
                return null;
            };
            parsed.until = std.meta.stringToEnum(client.WaitCondition, raw) orelse {
                try ctx.stderr.print("jig session send: unknown --until condition '{s}'\n", .{raw});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch {
                _ = try missingArg(ctx, "send", arg);
                return null;
            };
            parsed.timeout_ms = parseSecondsMs(raw) catch {
                _ = try badNumber(ctx, "send", arg, raw);
                return null;
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session send: unknown flag '{s}'\n", .{arg});
            return null;
        } else if (target == null) {
            target = arg;
        } else if (parsed.text == null) {
            parsed.text = arg;
        } else {
            try ctx.stderr.print("jig session send: unexpected argument '{s}'\n", .{arg});
            return null;
        }
    }
    parsed.target = target orelse {
        try ctx.stderr.writeAll("jig session send: missing TARGET\n");
        return null;
    };
    return parsed;
}

fn cmdSend(ctx: *Context, args: []const []const u8) !u8 {
    const opts = (try parseSendArgs(ctx, args)) orelse return exit_usage;
    const text = if (opts.read_stdin or opts.text == null)
        try ctx.stdin.allocRemaining(ctx.arena, .limited(4 << 20))
    else
        opts.text.?;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        try ctx.stderr.writeAll("jig session send: empty prompt text\n");
        return exit_usage;
    }

    const rpc_timeout = opts.timeout_ms orelse client.default_rpc_timeout_ms;
    var opened = switch (try AttachedTarget.open(ctx, opts.target, opts.agent_num, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    var tracker: client.Tracker = undefined;
    if (opts.wait) {
        tracker = try client.Tracker.init(ctx.arena, opened.attached, opened.agent_id);
        const sub = opened.conn.callTracking(
            ctx.gpa,
            .{ .subscribe = opened.agent_id },
            &tracker,
            rpc_timeout,
        ) catch |err| return reportCallError(ctx, opened.conn, "subscribe", err);
        owned.deinit(ctx.gpa, sub);
    }

    const res = opened.conn.callTracking(
        ctx.gpa,
        .{ .submit = .{
            .agent = opened.agent_id,
            .text = text,
            .interrupt = opts.interrupt,
        } },
        if (opts.wait) &tracker else null,
        rpc_timeout,
    ) catch |err| return reportCallError(ctx, opened.conn, "submit", err);
    owned.deinit(ctx.gpa, res);

    if (!opts.wait) {
        if (opts.json_out) {
            try writeJsonLine(ctx.stdout, .{
                .id = opened.attached.session.id,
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
        opts.timeout_ms,
    ) catch |err| return reportCallError(ctx, opened.conn, "wait", err);

    if (opts.json_out) {
        try writeJsonLine(ctx.stdout, .{
            .id = opened.attached.session.id,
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

fn cmdTail(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var agent_flag: ?u32 = null;
    var max_turns: u32 = 4;
    var limit: u32 = 60;
    var include_tools = false;
    var timeout_ms: u64 = client.default_rpc_timeout_ms;
    var json_out = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--tools")) {
            include_tools = true;
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "tail", arg);
            agent_flag = parseU32(raw) catch return badNumber(ctx, "tail", arg, raw);
        } else if (std.mem.eql(u8, arg, "--turns")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "tail", arg);
            max_turns = parseU32(raw) catch return badNumber(ctx, "tail", arg, raw);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "tail", arg);
            limit = parseU32(raw) catch return badNumber(ctx, "tail", arg, raw);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "tail", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "tail", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session tail: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else {
            try ctx.stderr.print("jig session tail: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session tail: missing TARGET\n");
        return exit_usage;
    };
    var opened = switch (try AttachedTarget.open(ctx, raw, agent_flag, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const all_turns = client.replayTurns(
        ctx.gpa,
        ctx.arena,
        opened.conn,
        opened.agent_id,
        limit,
        include_tools,
        timeout_ms,
    ) catch |err| return reportCallError(ctx, opened.conn, "replay", err);

    const start_at = if (max_turns == 0 or all_turns.len <= max_turns) 0 else all_turns.len - max_turns;
    const shown = all_turns[start_at..];

    const info = opened.conn.status(ctx.gpa, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "status", err);
    defer info.deinit(ctx.gpa);

    if (json_out) {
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
            .user => {
                if (turn.from.len > 0) {
                    try ctx.stdout.print("[from {s}]\n", .{turn.from});
                } else {
                    try ctx.stdout.writeAll("[user]\n");
                }
            },
            .assistant => try ctx.stdout.writeAll("[assistant]\n"),
            .event => try ctx.stdout.print("[event:{s}]\n", .{turn.source}),
        }
        if (turn.text.len > 0) {
            try ctx.stdout.writeAll(turn.text);
            if (!std.mem.endsWith(u8, turn.text, "\n")) try ctx.stdout.writeByte('\n');
        }
        for (turn.tools) |tool| {
            const mark = if (tool.is_error) "err" else "ok";
            try ctx.stdout.print("  tool {s} ({s}): {s}\n", .{ tool.name, mark, tool.summary });
        }
    }
    return exit_ok;
}

fn cmdWait(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var agent_flag: ?u32 = null;
    var condition: client.WaitCondition = .quiescent;
    var timeout_ms: ?u64 = null;
    var json_out = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "wait", arg);
            agent_flag = parseU32(raw) catch return badNumber(ctx, "wait", arg, raw);
        } else if (std.mem.eql(u8, arg, "--until")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "wait", arg);
            condition = std.meta.stringToEnum(client.WaitCondition, raw) orelse {
                try ctx.stderr.print("jig session wait: unknown --until condition '{s}'\n", .{raw});
                return exit_usage;
            };
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "wait", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "wait", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session wait: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else {
            try ctx.stderr.print("jig session wait: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session wait: missing TARGET\n");
        return exit_usage;
    };
    const rpc_timeout = timeout_ms orelse client.default_rpc_timeout_ms;
    var opened = switch (try AttachedTarget.open(ctx, raw, agent_flag, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    var tracker = try client.Tracker.init(ctx.arena, opened.attached, opened.agent_id);
    const sub = opened.conn.callTracking(ctx.gpa, .{ .subscribe = opened.agent_id }, &tracker, rpc_timeout) catch |err|
        return reportCallError(ctx, opened.conn, "subscribe", err);
    owned.deinit(ctx.gpa, sub);

    const outcome = client.waitUntil(ctx.gpa, opened.conn, &tracker, condition, false, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "wait", err);

    if (json_out) {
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

fn cmdEvents(ctx: *Context, args: []const []const u8) !u8 {
    const opts = (try parseBasicArgs(ctx, "events", args, true, false)) orelse return exit_usage;
    const rpc_timeout = opts.timeout_ms orelse client.default_rpc_timeout_ms;
    var opened = switch (try AttachedTarget.open(ctx, opts.target, opts.agent_num, rpc_timeout)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const sub = opened.conn.call(ctx.gpa, .{ .subscribe = opened.agent_id }, rpc_timeout) catch |err|
        return reportCallError(ctx, opened.conn, "subscribe", err);
    owned.deinit(ctx.gpa, sub);

    var timed_out: std.atomic.Value(bool) = .init(false);
    var timer: ?Io.Future(void) = if (opts.timeout_ms) |ms|
        ctx.io.concurrent(client.hangUpAfter, .{ ctx.io, opened.conn.stream, ms, &timed_out }) catch null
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

fn cmdInterrupt(ctx: *Context, args: []const []const u8) !u8 {
    const opts = (try parseBasicArgs(ctx, "interrupt", args, true, true)) orelse return exit_usage;
    const timeout_ms = opts.timeout_ms orelse client.default_rpc_timeout_ms;
    var opened = switch (try AttachedTarget.open(ctx, opts.target, opts.agent_num, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const res = opened.conn.call(ctx.gpa, .{ .interrupt = opened.agent_id }, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "interrupt", err);
    owned.deinit(ctx.gpa, res);

    if (opts.json_out) {
        try writeJsonLine(ctx.stdout, .{ .agent = opened.agent_id, .interrupted = true });
        return exit_ok;
    }
    try ctx.stdout.print("interrupted {s}\n", .{opened.agent_id});
    return exit_ok;
}

fn cmdTitle(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var title_raw: ?[]const u8 = null;
    var agent_flag: ?u32 = null;
    var timeout_ms: u64 = client.default_rpc_timeout_ms;
    var json_out = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "title", arg);
            agent_flag = parseU32(raw) catch return badNumber(ctx, "title", arg, raw);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "title", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "title", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session title: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else if (title_raw == null) {
            title_raw = arg;
        } else {
            try ctx.stderr.print("jig session title: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session title: missing TARGET\n");
        return exit_usage;
    };
    const title = title_raw orelse {
        try ctx.stderr.writeAll("jig session title: missing TITLE\n");
        return exit_usage;
    };
    var opened = switch (try AttachedTarget.open(ctx, raw, agent_flag, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const res = opened.conn.call(ctx.gpa, .{ .set_title = .{
        .agent = opened.agent_id,
        .title = title,
    } }, timeout_ms) catch |err| return reportCallError(ctx, opened.conn, "set_title", err);
    owned.deinit(ctx.gpa, res);

    if (json_out) {
        try writeJsonLine(ctx.stdout, .{ .agent = opened.agent_id, .title = title });
        return exit_ok;
    }
    try ctx.stdout.print("{s}: {s}\n", .{ opened.agent_id, title });
    return exit_ok;
}

fn cmdRestart(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var mode: protocol.RestartRequest.Mode = .auto;
    var timeout_ms: u64 = client.default_rpc_timeout_ms;
    var json_out = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--force")) {
            mode = .force;
        } else if (std.mem.eql(u8, arg, "--cancel")) {
            mode = .cancel;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "restart", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "restart", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session restart: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else {
            try ctx.stderr.print("jig session restart: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session restart: missing TARGET\n");
        return exit_usage;
    };
    var opened = switch (try AttachedTarget.open(ctx, raw, null, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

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
    if (json_out) {
        try writeJsonLine(ctx.stdout, .{
            .id = opened.attached.session.id,
            .outcome = @tagName(restart.outcome),
            .reason = restart.reason,
        });
        return exit_ok;
    }
    if (restart.reason.len > 0) {
        try ctx.stdout.print("{s}: {s} ({s})\n", .{
            opened.attached.session.id,
            @tagName(restart.outcome),
            restart.reason,
        });
    } else {
        try ctx.stdout.print("{s}: {s}\n", .{ opened.attached.session.id, @tagName(restart.outcome) });
    }
    return exit_ok;
}

fn cmdStop(ctx: *Context, args: []const []const u8) !u8 {
    const opts = (try parseBasicArgs(ctx, "stop", args, false, true)) orelse return exit_usage;
    const timeout_ms = opts.timeout_ms orelse client.default_rpc_timeout_ms;
    var opened = switch (try AttachedTarget.open(ctx, opts.target, null, timeout_ms)) {
        .ok => |v| v,
        .exit => |code| return code,
    };
    defer opened.deinit(ctx.gpa);

    const res = opened.conn.call(ctx.gpa, .stop, timeout_ms) catch |err|
        return reportCallError(ctx, opened.conn, "stop", err);
    owned.deinit(ctx.gpa, res);

    if (opts.json_out) {
        try writeJsonLine(ctx.stdout, .{ .id = opened.attached.session.id, .stopped = true });
        return exit_ok;
    }
    try ctx.stdout.print("stopped {s}\n", .{opened.attached.session.id});
    return exit_ok;
}

fn cmdRpc(ctx: *Context, args: []const []const u8) !u8 {
    var target_raw: ?[]const u8 = null;
    var method_raw: ?[]const u8 = null;
    var params_raw: ?[]const u8 = null;
    var attach_first = false;
    var timeout_ms: u64 = client.default_rpc_timeout_ms;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--attach")) {
            attach_first = true;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const raw = nextValue(args, &idx) catch return missingArg(ctx, "rpc", arg);
            timeout_ms = parseSecondsMs(raw) catch return badNumber(ctx, "rpc", arg, raw);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try ctx.stderr.print("jig session rpc: unknown flag '{s}'\n", .{arg});
            return exit_usage;
        } else if (target_raw == null) {
            target_raw = arg;
        } else if (method_raw == null) {
            method_raw = arg;
        } else if (params_raw == null) {
            params_raw = arg;
        } else {
            try ctx.stderr.print("jig session rpc: unexpected argument '{s}'\n", .{arg});
            return exit_usage;
        }
    }
    const raw = target_raw orelse {
        try ctx.stderr.writeAll("jig session rpc: missing TARGET\n");
        return exit_usage;
    };
    const method = method_raw orelse {
        try ctx.stderr.writeAll("jig session rpc: missing METHOD\n");
        return exit_usage;
    };
    const resolved = (try resolveTarget(ctx, raw)) orelse return exit_err;
    const conn = (try connectTarget(ctx, resolved.socket)) orelse return exit_err;
    defer conn.close();

    if (attach_first) {
        const attached = conn.attach(ctx.gpa, "jig-session", timeout_ms) catch |err|
            return reportCallError(ctx, conn, "attach", err);
        attached.deinit(ctx.gpa);
    }

    const line = conn.callRaw(ctx.arena, method, params_raw, timeout_ms) catch |err|
        return reportCallError(ctx, conn, "rpc", err);
    try ctx.stdout.writeAll(line);
    try ctx.stdout.writeByte('\n');
    return exit_ok;
}

fn missingArg(ctx: *Context, sub: []const u8, flag: []const u8) !u8 {
    try ctx.stderr.print("jig session {s}: {s} requires a value\n", .{ sub, flag });
    return exit_usage;
}

fn badNumber(ctx: *Context, sub: []const u8, flag: []const u8, raw: []const u8) !u8 {
    try ctx.stderr.print("jig session {s}: invalid value for {s}: '{s}'\n", .{ sub, flag, raw });
    return exit_usage;
}

const testing = std.testing;
const helpers = @import("../testing.zig");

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
}

test "jig session lifecycle end-to-end against a real fake-model core" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const jig_exe = try helpers.builtJig(arena, io);
    var tmp = try helpers.TempDir.init(io);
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

    const started = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "start", "--cwd", work, "--model", "fake", "--title", "demo-session", "--no-init", "--json",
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
        "send", st.id, "hello from cli", "--wait", "--timeout", "10", "--json",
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

    const tail_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "tail", st.id, "--turns", "4", "--json" });
    try testing.expectEqual(exit_ok, tail_res.code);
    try testing.expect(std.mem.find(u8, tail_res.stdout, "hello from cli") != null);

    const wait_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "wait", st.id, "--until", "quiescent", "--timeout", "5", "--json",
    });
    try testing.expectEqual(exit_ok, wait_res.code);
    try testing.expect(std.mem.find(u8, wait_res.stdout, "\"quiescent\"") != null);

    const inspect_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "inspect", st.id, "--json" });
    try testing.expectEqual(exit_ok, inspect_res.code);
    try testing.expect(std.mem.find(u8, inspect_res.stdout, "\"renamed-session\"") != null);
    try testing.expect(std.mem.find(u8, inspect_res.stdout, "\"models\"") == null);

    const inspect_full = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "inspect", st.id, "--full", "--json",
    });
    try testing.expectEqual(exit_ok, inspect_full.code);
    try testing.expect(std.mem.find(u8, inspect_full.stdout, "\"models\"") != null);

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

    const events_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "events", st.id, "--timeout", "0.05",
    });
    try testing.expectEqual(exit_timeout, events_res.code);

    const status_human = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "status", st.id });
    try testing.expectEqual(exit_ok, status_human.code);
    try testing.expect(std.mem.find(u8, status_human.stdout, "renamed-session") != null);

    const stop_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "stop", st.id, "--json" });
    try testing.expectEqual(exit_ok, stop_res.code);
    try testing.expect(std.mem.find(u8, stop_res.stdout, "\"stopped\":true") != null);

    const all_res = try runInMemory(arena, io, &env, work, jig_exe, "", &.{
        "ls", "--all", "--limit", "1", "--json",
    });
    try testing.expectEqual(exit_ok, all_res.code);
    try testing.expect(std.mem.find(u8, all_res.stdout, st.id) != null);

    const all_human = try runInMemory(arena, io, &env, work, jig_exe, "", &.{ "ls", "--all", "--limit", "1" });
    try testing.expectEqual(exit_ok, all_human.code);
    try testing.expect(std.mem.find(u8, all_human.stdout, "\tsaved\t-\t") != null);
}
